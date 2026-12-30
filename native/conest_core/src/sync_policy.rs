//! Own-device resource plans. A single input snapshot yields consistent
//! permissions for live events, history pages and file blocks.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Speed {
    Steady,
    Fast,
    Paused,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Decision {
    Steady,
    Fast,
    Paused,
    Cold,
    LowBattery,
    Saver,
    UnconfirmedFast,
    MeteredFast,
    MeteredFile,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Resources {
    pub speed: Speed,
    pub confirmed: bool,
    pub cold: bool,
    pub foreground: bool,
    pub charging: bool,
    pub metered: bool,
    pub battery_low: bool,
    pub saver: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Plan {
    pub live: Decision,
    pub history: Decision,
    pub file: Decision,
}

impl Resources {
    pub fn plan(self) -> Plan {
        use Decision::*;
        let live = match self.speed {
            Speed::Steady => Steady,
            Speed::Fast => Fast,
            Speed::Paused => Paused,
        };
        let history = if self.speed == Speed::Paused {
            Paused
        } else if self.cold && !self.foreground && (!self.charging || self.metered) {
            Cold
        } else if self.battery_low && !self.charging {
            LowBattery
        } else if self.saver && !self.charging {
            Saver
        } else if self.speed == Speed::Steady {
            Steady
        } else if !self.confirmed {
            UnconfirmedFast
        } else if self.metered {
            MeteredFast
        } else {
            Fast
        };
        let file = match history {
            Steady | UnconfirmedFast | MeteredFast if self.metered => MeteredFile,
            other => other,
        };
        Plan {
            live,
            history,
            file,
        }
    }
}

/// Consent belongs to a single live session. Neither a backward wall-clock
/// correction nor a suspended clock may lengthen the user's permission.
pub fn fast_confirmed(previous_us: i64, wall_us: i64, elapsed_us: i64, window_us: i64) -> bool {
    previous_us >= 0
        && wall_us >= previous_us
        && wall_us < window_us
        && (0..window_us).contains(&elapsed_us)
}

#[test]
fn fast_consent_expires_at_the_first_clock_boundary_or_rollback() {
    const HOUR: i64 = 3_600_000_000;
    let active = |previous, wall, elapsed| fast_confirmed(previous, wall, elapsed, 6 * HOUR);
    assert!(active(0, 0, 0));
    assert!(active(HOUR, 6 * HOUR - 1, 6 * HOUR - 1));
    assert!(!active(5 * HOUR, HOUR, 5 * HOUR));
    assert!(!active(0, 0, 6 * HOUR));
    assert!(!active(0, 6 * HOUR, 0));
    assert!(!active(0, i64::MIN, 0));
    assert!(!active(0, i64::MAX, 0));
}

/// Number of days to include per category, with zero meaning disabled
/// and 255 meaning unrestricted. The order follows the wire categories.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Scope(pub [u8; 6]);

impl Scope {
    pub fn intersect(self, other: Self) -> Self {
        Self(std::array::from_fn(|i| self.0[i].min(other.0[i])))
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FileRequest {
    Live,
    History,
    Manual,
}

impl Scope {
    /// File metadata follows the chat. An explicit download can retrieve
    /// bytes outside an automatic window, but never override a chat opt-out.
    pub fn file_allowed(
        self,
        request: FileRequest,
        saved: bool,
        media: bool,
        legacy: bool,
        descriptor_age_us: u64,
        message_age_us: u64,
    ) -> bool {
        if self.0[if saved { 5 } else { 0 }] == 0 {
            return false;
        }
        if request == FileRequest::Manual {
            return true;
        }
        if legacy {
            // Only a missing preference field carries this exception.
            return self.0 == [30, 0, 0, 255, 255, 255] && request == FileRequest::Live;
        }
        match self.0[if media { 1 } else { 2 }] {
            255 => true,
            days @ (7 | 30 | 90) => {
                let cutoff = u64::from(days) * 86_400_000_000;
                descriptor_age_us.max(message_age_us) < cutoff
            }
            _ => false,
        }
    }
}

#[test]
fn files_require_the_chat_and_both_automatic_ages() {
    use FileRequest::*;
    let scope = Scope([0, 7, 0, 0, 0, 255]);
    let limit = 7 * 86_400_000_000;
    for request in [Live, History] {
        assert!(scope.file_allowed(request, true, true, false, limit - 1, limit - 1));
        assert!(!scope.file_allowed(request, true, true, false, 1, limit));
        assert!(!scope.file_allowed(request, true, true, false, limit, 1));
        assert!(!scope.file_allowed(request, true, false, false, 0, 0));
        assert!(!scope.file_allowed(request, false, true, false, 0, 0));
    }
    assert!(scope.file_allowed(Manual, true, false, false, limit, limit));
    assert!(!scope.file_allowed(Manual, false, true, false, 0, 0));
    let legacy = Preferences::Legacy.normalize(30).unwrap().0;
    assert!(legacy.file_allowed(Live, true, false, true, 0, 0));
    assert!(!legacy.file_allowed(History, true, false, true, 0, 0));
    assert!(!legacy.file_allowed(Live, true, false, false, 0, 0));
}

/// Microseconds of queued work before and after a capped sync operation.
/// Time is relative to the observation. No wall clock crosses the boundary.
/// A refund requires the caller to own the most recent reservation.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Pace {
    Reserve { max_wait: u64 },
    Refund,
}

impl Pace {
    pub fn remaining(self, busy: u64, bytes: u64, rate: u64) -> Option<u64> {
        const EXACT: u64 = (1 << 53) - 1;
        if bytes == 0 || rate == 0 || busy > EXACT {
            return None;
        }
        let cost = (u128::from(bytes) * 1_000_000).div_ceil(u128::from(rate));
        if cost > u128::from(EXACT) {
            return None;
        }
        let cost = cost as u64;
        match self {
            Self::Reserve { max_wait } if busy <= max_wait && cost <= EXACT - busy => {
                Some(busy + cost)
            }
            Self::Reserve { .. } => None,
            Self::Refund => Some(busy.saturating_sub(cost)),
        }
    }
}

/// Sibling receipts describe a copy of an outbound row. The original
/// device alone announces a completed file. A receiving sibling may
/// consume that proof only for the same file, sender and destination.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LinkedReceipt {
    Announce,
    Delivered,
    Read,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
pub enum ReceiptUpdate {
    Ignore,
    Announce,
    Deliver,
    Read,
    DeliverAndRead,
}

#[derive(Clone, Copy, Debug)]
pub struct LinkedRow {
    pub outbound: bool,
    pub deleted: bool,
    pub exact: bool,
    pub completion: bool,
    pub local_origin: bool,
    pub sibling_origin: bool,
    pub recipient: bool,
    pub shared: bool,
    pub transferring: bool,
}

impl LinkedRow {
    pub fn receipt(self, action: LinkedReceipt, state: u8) -> ReceiptUpdate {
        use ReceiptUpdate::*;
        // Persisted delivery order: pending/local/relayed, delivered/read,
        // canceled/failed. A generic read may also mark preceding text.
        if !self.outbound || self.deleted || !self.exact || state > 6 {
            return Ignore;
        }
        if self.completion && (!self.recipient || self.transferring) {
            return Ignore;
        }
        if action == LinkedReceipt::Announce {
            return if self.completion && self.local_origin && matches!(state, 3 | 4) {
                Announce
            } else {
                Ignore
            };
        }
        if self.completion
            && (!self.sibling_origin || self.local_origin || !self.shared || state >= 5)
        {
            return Ignore;
        }
        match (action, state) {
            (LinkedReceipt::Delivered, 0..=2) => Deliver,
            (LinkedReceipt::Read, 0..=2) if self.completion => DeliverAndRead,
            (LinkedReceipt::Read, _) => Read,
            _ => Ignore,
        }
    }
}

#[test]
fn only_the_origin_announces_completed_files_and_only_a_copy_can_consume_them() {
    use LinkedReceipt as Event;
    use ReceiptUpdate::*;
    let origin = LinkedRow {
        outbound: true,
        deleted: false,
        exact: true,
        completion: true,
        local_origin: true,
        sibling_origin: false,
        recipient: true,
        shared: true,
        transferring: false,
    };
    let copy = LinkedRow {
        local_origin: false,
        sibling_origin: true,
        ..origin
    };
    for state in 0..=6 {
        assert_eq!(
            origin.receipt(Event::Announce, state),
            if matches!(state, 3 | 4) {
                Announce
            } else {
                Ignore
            }
        );
        assert_eq!(copy.receipt(Event::Announce, state), Ignore);
        assert_eq!(origin.receipt(Event::Read, state), Ignore);
        assert_eq!(
            copy.receipt(Event::Delivered, state),
            if state <= 2 { Deliver } else { Ignore }
        );
        assert_eq!(
            copy.receipt(Event::Read, state),
            match state {
                0..=2 => DeliverAndRead,
                3 | 4 => Read,
                _ => Ignore,
            }
        );
        let text = LinkedRow {
            completion: false,
            ..copy
        };
        assert_eq!(text.receipt(Event::Read, state), Read);
        for rejected in [
            LinkedRow {
                outbound: false,
                ..copy
            },
            LinkedRow {
                deleted: true,
                ..copy
            },
            LinkedRow {
                exact: false,
                ..copy
            },
            LinkedRow {
                local_origin: true,
                ..copy
            },
            LinkedRow {
                sibling_origin: false,
                ..copy
            },
            LinkedRow {
                recipient: false,
                ..copy
            },
            LinkedRow {
                shared: false,
                ..copy
            },
            LinkedRow {
                transferring: true,
                ..copy
            },
        ] {
            assert_eq!(rejected.receipt(Event::Read, state), Ignore);
            assert_eq!(rejected.receipt(Event::Delivered, state), Ignore);
        }
    }
}

/// These operations have different replacement scopes even when their
/// transport class is the same. A batch or opaque legacy delivery cannot
/// be replaced by an event that happens to match its first member.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QueueOperation {
    Control,
    Sent,
    Received,
    Seen,
    FileInventory,
    FileQuery,
    ContactPull,
    ContactPage,
    Read,
    GroupState,
    Digest,
    Reach,
    Settings,
    State,
    GroupMessage,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QueuePriority {
    Hint,
    Control,
    Message,
}

/// One sibling's pending events, excluding already superseded entries.
/// Each triple holds the priority, elapsed microseconds since the earliest
/// event, and its original ordinal. The ordinal makes equal times stable
/// even when a restored queue is processed in several batches.
///
/// Partition in place so the first returned count of rows can retire.
/// Reserving one slot for the new event leaves at most capacity - 1 rows.
/// The caller preserves the original order of the surviving envelopes.
pub fn retire_queue(rows: &mut [[u64; 3]], capacity: usize) -> Option<usize> {
    if capacity == 0
        || rows
            .iter()
            .any(|row| row[0] > QueuePriority::Message as u64)
    {
        return None;
    }
    let remove = rows.len().saturating_sub(capacity - 1);
    if remove > 0 {
        rows.select_nth_unstable(remove - 1);
    }
    Some(remove)
}

/// A pending received message belongs to the newest contiguous suffix of
/// this peer's queue that fits both limits. The incoming message takes one
/// slot. Rejection leaves every existing row untouched.
pub fn keep_received(
    newest_first: &[u32],
    incoming: u32,
    capacity: u32,
    characters: u32,
    replay: bool,
) -> Option<usize> {
    if incoming == 0 {
        return None;
    }
    let slots = capacity.checked_sub(1)? as usize;
    let mut remaining = characters.checked_sub(incoming)?;
    let mut keep = 0;
    for &length in newest_first.iter().take(slots) {
        let Some(next) = remaining.checked_sub(length) else {
            break;
        };
        remaining = next;
        keep += 1;
    }
    // A session reset can replay older accepted controls. They may fill
    // spare capacity but can never displace a newer pending message.
    (!replay || keep == newest_first.len()).then_some(keep)
}

#[test]
fn received_messages_keep_only_the_newest_contiguous_rows_after_admission() {
    let lengths = [2, 4, 1, 1];
    assert_eq!(keep_received(&lengths, 1, 5, 9, false), Some(4));
    assert_eq!(keep_received(&lengths, 1, 5, 7, false), Some(2));
    assert_eq!(keep_received(&lengths, 1, 5, 6, false), Some(1));
    assert_eq!(keep_received(&lengths, 1, 2, 9, false), Some(1));
    assert_eq!(keep_received(&lengths, 1, 1, 9, false), Some(0));
    assert_eq!(keep_received(&lengths, 1, 0, 9, false), None);
    assert_eq!(keep_received(&lengths, 10, 5, 9, false), None);
    assert_eq!(keep_received(&lengths, 0, 5, 9, false), None);
    assert_eq!(
        keep_received(&[u32::MAX, 1], 1, 5, u32::MAX, false),
        Some(0)
    );
    assert_eq!(keep_received(&[], 1, 1, 1, false), Some(0));
    assert_eq!(keep_received(&lengths, 1, 5, 9, true), Some(4));
    assert_eq!(keep_received(&lengths, 1, 4, 9, true), None);
    assert_eq!(keep_received(&lengths, 1, 5, 8, true), None);
}

#[test]
fn pressure_reserves_one_slot_prioritizing_messages_and_breaking_ties_by_queue_order() {
    let mut rows = [[2, 0, 0], [0, u64::MAX, 1], [1, 0, 2], [0, 5, 3], [0, 5, 4]];
    let original = rows;
    assert_eq!(retire_queue(&mut rows, 0), None);
    assert_eq!(retire_queue(&mut rows, 6), Some(0));
    assert_eq!(rows, original);
    assert_eq!(retire_queue(&mut rows, 5), Some(1));
    assert_eq!(rows[0], original[3]);
    assert_eq!(retire_queue(&mut rows, 2), Some(4));
    assert_eq!(rows[4], original[0]);
    assert_eq!(retire_queue(&mut rows, 1), Some(5));
    assert_eq!(retire_queue(&mut [[3, 0, 0]], 1), None);
    assert_eq!(retire_queue(&mut [], 1), Some(0));
}

#[test]
fn pressure_on_an_imported_backlog_keeps_the_same_best_rows_across_batches() {
    let mut rows: Vec<_> = (0..10_003).map(|i| [i % 3, 91 - (i % 92), i]).collect();
    let mut retained = Vec::new();
    for batch in rows.chunks(521) {
        retained.extend_from_slice(batch);
        let drop = retire_queue(&mut retained, 500).unwrap();
        retained.drain(..drop);
    }
    retained.sort_unstable();
    rows.sort_unstable();
    assert_eq!(retained, &rows[rows.len() - 499..]);
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct QueueSlot {
    pub priority: QueuePriority,
    /// Required fields in addition to the sibling and operation itself.
    /// No key means this row always gets its own slot.
    pub key: Option<u8>,
}

impl QueueOperation {
    pub fn slot(self, fields: u8, single: bool) -> QueueSlot {
        use QueueOperation::*;
        const CHAT: u8 = 1;
        const ITEM: u8 = 2;
        const TARGET: u8 = 4;
        if !single {
            return QueueSlot {
                priority: QueuePriority::Message,
                key: None,
            };
        }
        let priority = match self {
            Seen | FileInventory | FileQuery => QueuePriority::Hint,
            Sent | Received => QueuePriority::Message,
            _ => QueuePriority::Control,
        };
        let required = match self {
            Read | GroupState => Some(CHAT),
            State | GroupMessage => Some(CHAT | ITEM),
            _ if fields & CHAT != 0 => None,
            ContactPull | ContactPage => Some(TARGET),
            Digest | Reach | Settings => Some(0),
            FileInventory | FileQuery => Some(ITEM),
            _ => None,
        };
        QueueSlot {
            priority,
            key: required.filter(|mask| fields & mask == *mask),
        }
    }
}

#[test]
fn one_queue_slot_never_claims_an_unrelated_delivery() {
    use QueueOperation::*;
    for (operation, key) in [
        (Read, 1),
        (GroupState, 1),
        (State, 3),
        (GroupMessage, 3),
        (FileInventory, 2),
        (FileQuery, 2),
        (ContactPull, 4),
        (ContactPage, 4),
        (Settings, 0),
        (Reach, 0),
        (Digest, 0),
    ] {
        assert_eq!(operation.slot(key, true).key, Some(key));
        assert_eq!(operation.slot(key, false).key, None);
        for bit in [1, 2, 4] {
            if key & bit != 0 {
                assert_eq!(operation.slot(key ^ bit, true).key, None);
            }
        }
    }
    for operation in [Control, Sent, Received, Seen] {
        assert_eq!(operation.slot(7, true).key, None);
    }
    assert_eq!(Read.slot(3, true).key, Some(1));
    assert_eq!(FileInventory.slot(3, true).key, None);
    assert_eq!(Seen.slot(0, true).priority, QueuePriority::Hint);
    assert_eq!(Read.slot(1, true).priority, QueuePriority::Control);
    assert_eq!(Seen.slot(0, false).priority, QueuePriority::Message);
}

/// Only account sync events use this outbox. Receipts for other users have
/// their own retry limits and never have their creation time refreshed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Event {
    Unknown,
    Control,
    HistoryRequest,
    HistoryPage,
    Digest,
    HistoryWait,
    FileInventory,
    FileQuery,
    GroupMessage,
    TelegramMessage,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Traffic {
    Live,
    History,
    File,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Resume {
    Keep,
    Renew,
    Discard,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Outbox {
    pub traffic: Traffic,
    pub drop_paused: bool,
    pub drop_unconfirmed: bool,
    pub resume: Resume,
    pub expired: bool,
    pub retry_seconds: u32,
}

impl Event {
    pub fn outbox(self, age_us: i64, attempts: u64) -> Outbox {
        use Event::*;
        const HOUR_US: i64 = 3_600_000_000;
        let traffic = match self {
            Unknown | HistoryRequest | HistoryPage | Digest => Traffic::History,
            FileInventory | FileQuery => Traffic::File,
            Control | HistoryWait | GroupMessage | TelegramMessage => Traffic::Live,
        };
        let drop_paused = matches!(self, HistoryPage | FileInventory | FileQuery);
        let drop_unconfirmed = drop_paused || matches!(self, GroupMessage | TelegramMessage);
        // Waits are relative to the original request. A resumed outbox must
        // never start a second delay. Other events get their lifetime back.
        let resume = match self {
            HistoryWait => Resume::Discard,
            _ if age_us > HOUR_US => Resume::Renew,
            _ => Resume::Keep,
        };
        let retry_seconds = match attempts {
            0 | 1 => 5,
            2..=30 => 15,
            31..=148 => 15 * (attempts as u32 - 29),
            _ => 1800,
        };
        Outbox {
            traffic,
            drop_paused,
            drop_unconfirmed,
            resume,
            expired: age_us > 14 * 24 * HOUR_US,
            retry_seconds,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Decision::*;

    #[test]
    fn pacing_checks_wait_before_admission_and_rounds_up() {
        let pace = Pace::Reserve { max_wait: 3_000 };
        assert_eq!(pace.remaining(3_000, 1, 4_000_000), Some(3_001));
        assert_eq!(pace.remaining(3_001, 1, 4_000_000), None);
        assert_eq!(pace.remaining(0, 0, 1), None);
        assert_eq!(pace.remaining(0, 1, 0), None);
        assert_eq!(pace.remaining(0, u64::MAX, 1), None);
        assert_eq!(pace.remaining(0, u64::MAX, u64::MAX), Some(1_000_000));
        assert_eq!(Pace::Refund.remaining(11, 3, 262_144), Some(0));
        assert_eq!(Pace::Refund.remaining(14, 3, 262_144), Some(2));
        let high = Pace::Reserve { max_wait: u64::MAX };
        assert_eq!(high.remaining((1 << 53) - 1, 1, 4_000_000), None);
        assert_eq!(Pace::Refund.remaining(1 << 53, 1, 1), None);
    }

    #[test]
    fn paused_sync_retains_requests_but_not_relative_waits_or_stale_pages() {
        use Event::*;
        let hour = 3_600_000_000;
        let lifetime = 14 * 24 * hour;
        let page = HistoryPage.outbox(0, 0);
        assert!(page.drop_paused && page.drop_unconfirmed);
        assert_eq!(page.traffic, Traffic::History);
        assert_eq!(Unknown.outbox(-1, 0).traffic, Traffic::History);
        for event in [FileInventory, FileQuery] {
            let item = event.outbox(0, 0);
            assert_eq!(item.traffic, Traffic::File);
            assert!(item.drop_paused && item.drop_unconfirmed);
        }
        for event in [GroupMessage, TelegramMessage] {
            let item = event.outbox(0, 0);
            assert!(!item.drop_paused && item.drop_unconfirmed);
        }
        for age in [i64::MIN, 0, hour, hour + 1, lifetime, lifetime + 1] {
            assert_eq!(HistoryWait.outbox(age, 0).resume, Resume::Discard);
            let request = HistoryRequest.outbox(age, 0);
            assert!(!request.drop_paused && !request.drop_unconfirmed);
            assert_eq!(request.resume == Resume::Renew, age > hour);
            assert_eq!(request.expired, age > lifetime);
        }
        for (attempts, delay) in [
            (0, 5),
            (1, 5),
            (2, 15),
            (30, 15),
            (31, 30),
            (148, 1785),
            (149, 1800),
            (u64::MAX, 1800),
        ] {
            assert_eq!(Digest.outbox(0, attempts).retry_seconds, delay);
        }
    }

    #[test]
    fn one_hundred_mb_requires_twenty_four_steady_turns() {
        let pace = Pace::Reserve {
            max_wait: 180_000_000,
        };
        let mut bytes = 100_000_000_u64;
        let mut scheduled = 0;
        let mut busy = 0;
        let mut turns = 0;
        while bytes > 0 {
            let block = bytes.min(4 << 20);
            let next = pace.remaining(busy, block, 256 << 10).unwrap();
            assert_eq!(Pace::Refund.remaining(next, block, 256 << 10), Some(busy));
            scheduled += busy;
            busy = next - busy;
            bytes -= block;
            turns += 1;
        }
        assert_eq!(
            (turns, scheduled, scheduled + busy),
            (24, 368_000_000, 381_469_727)
        );
    }

    #[test]
    fn resources_never_bypass_a_hold_or_grant_unconfirmed_fast() {
        for speed in [Speed::Steady, Speed::Fast, Speed::Paused] {
            for bits in 0..128 {
                let input = Resources {
                    speed,
                    confirmed: bits & 1 != 0,
                    cold: bits & 2 != 0,
                    foreground: bits & 4 != 0,
                    charging: bits & 8 != 0,
                    metered: bits & 16 != 0,
                    battery_low: bits & 32 != 0,
                    saver: bits & 64 != 0,
                };
                let plan = input.plan();
                if speed == Speed::Paused {
                    assert_eq!([plan.live, plan.history, plan.file], [Paused; 3]);
                    continue;
                }
                assert!(matches!(plan.live, Steady | Fast));
                if input.cold && !input.foreground && (!input.charging || input.metered) {
                    assert_eq!(plan.history, Cold);
                }
                if !input.charging && (input.battery_low || input.saver) {
                    assert!(matches!(plan.history, Cold | LowBattery | Saver));
                }
                if input.metered {
                    assert!(matches!(plan.file, Cold | LowBattery | Saver | MeteredFile));
                } else {
                    assert_eq!(plan.history, plan.file);
                }
                if plan.history == Fast {
                    assert!(speed == Speed::Fast && input.confirmed && !input.metered);
                }
            }
        }
    }

    #[test]
    fn category_limits_never_expand_across_a_pair() {
        let a = Scope([30, 0, 7, 255, 0, 255]);
        let b = Scope([7, 90, 255, 255, 255, 0]);
        assert_eq!(a.intersect(b), Scope([7, 0, 7, 255, 0, 0]));
        assert_eq!(a.intersect(b), b.intersect(a));
        assert_eq!(a.intersect(a), a);
    }
}

/// A preset is applied only on an explicit choice. Decoding the categories
/// of a saved preference always uses Explicit, even if its label says Full.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Preferences {
    Explicit([u8; 6]),
    Full,
    ContactsOnly,
    Independent,
    Legacy,
}

impl Preferences {
    pub fn normalize(self, requested: i64) -> Option<(Scope, u8)> {
        // Nearest supported choice, breaking ties toward the shorter one.
        let days = match requested {
            ..=18 => 7,
            19..=60 => 30,
            _ => 90,
        };
        let amounts = match self {
            Self::Explicit(values) => values,
            Self::Full => [1, 1, 1, 2, 2, 2],
            Self::ContactsOnly => [0, 0, 0, 2, 2, 0],
            Self::Independent => [0; 6],
            Self::Legacy => [1, 0, 0, 2, 2, 2],
        };
        let mut limits = [0; 6];
        for (limit, amount) in limits.iter_mut().zip(amounts) {
            *limit = match amount {
                0 => 0,
                1 => days,
                2 => 255,
                _ => return None,
            };
        }
        Some((Scope(limits), days))
    }
}

/// Every recent category follows the proposed date window. Its expansion
/// requires consent, even if the category itself was already enabled.
/// Settings sharing and unrestricted direct chat history remain separate.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct CategoryEdit {
    pub changed: u8,
    pub expanded: u8,
    pub allowed: bool,
}

impl Scope {
    pub fn edit_categories(
        self,
        next: Self,
        days: u8,
        share_settings: bool,
        confirmed: bool,
    ) -> Option<CategoryEdit> {
        if !matches!(days, 7 | 30 | 90) {
            return None;
        }
        let mut changed = 0;
        let mut expanded = 0;
        for (i, (old, value)) in self.0.into_iter().zip(next.0).enumerate() {
            if old == value {
                continue;
            }
            if value != 0 {
                let allowed = match i {
                    0 => value == days,
                    1 | 2 | 5 => value == days || value == 255,
                    3 => value == 255,
                    4 => share_settings && value == 255,
                    _ => false,
                };
                if !allowed {
                    return None;
                }
            }
            changed |= 1 << i;
            if value > old {
                expanded |= 1 << i;
            }
        }
        Some(CategoryEdit {
            changed,
            expanded,
            allowed: expanded == 0 || confirmed,
        })
    }
}

#[test]
fn extending_the_period_rechecks_every_retained_recent_category() {
    let before = Scope([7, 7, 7, 255, 0, 255]);
    let after = Scope([30, 0, 30, 255, 0, 255]);
    let edit = before.edit_categories(after, 30, false, false).unwrap();
    assert_eq!(edit.changed, 7);
    assert_eq!(edit.expanded, 5);
    assert!(!edit.allowed);
    assert!(before.edit_categories(after, 7, false, true).is_none());
    assert!(
        before
            .edit_categories(after, 30, false, true)
            .unwrap()
            .allowed
    );
}

#[test]
fn category_expansion_needs_confirmation_even_when_another_is_disabled() {
    let before = Scope([30, 0, 0, 255, 0, 255]);
    let after = Scope([0, 30, 0, 255, 0, 255]);
    for confirmed in [false, true] {
        let edit = before.edit_categories(after, 30, false, confirmed).unwrap();
        assert_eq!(
            (edit.changed, edit.expanded, edit.allowed),
            (3, 2, confirmed)
        );
        for forbidden in [
            Scope([255, 0, 0, 255, 0, 255]),
            Scope([30, 90, 0, 255, 0, 255]),
            Scope([30, 0, 0, 255, 255, 255]),
        ] {
            assert!(
                before
                    .edit_categories(forbidden, 30, false, confirmed)
                    .is_none()
            );
        }
    }
    assert!(
        before
            .edit_categories(Scope([0; 6]), 30, false, false)
            .unwrap()
            .allowed
    );
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Edit {
    Unchanged,
    Narrow,
    Confirm,
    Expand,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct HistoryEdit {
    pub action: Edit,
    pub pending_days: u8,
    pub pending_all: bool,
}

impl Scope {
    /// This editor must not change an unrelated category, re-enable a
    /// disabled category or expand a window before storage acknowledges it.
    pub fn edit_history(
        self,
        custom: bool,
        days: i64,
        all: bool,
        confirmed: bool,
    ) -> Option<HistoryEdit> {
        let was = self.0[0];
        let saved = self.0[5];
        if !custom
            || !matches!(was, 7 | 30)
            || !matches!(days, 7 | 30)
            || (saved != 255 && saved != was)
            || self.0[1..5].iter().any(|v| !matches!(v, 0 | 255))
        {
            return None;
        }
        let days = days as u8;
        let was_all = saved == 255;
        let action = if days == was && all == was_all {
            Edit::Unchanged
        } else if days > was || (all && !was_all) {
            if confirmed {
                Edit::Expand
            } else {
                Edit::Confirm
            }
        } else {
            Edit::Narrow
        };
        Some(HistoryEdit {
            action,
            pending_days: was.min(days),
            pending_all: was_all && all,
        })
    }
}

#[cfg(test)]
mod preferences_tests {
    use super::*;
    #[test]
    fn normalize_no_implicit_expansion_or_arithmetic_overflow() {
        for (input, days) in [
            (i64::MIN, 7),
            (18, 7),
            (19, 30),
            (60, 30),
            (61, 90),
            (i64::MAX, 90),
        ] {
            let (limits, window) = Preferences::Legacy.normalize(input).unwrap();
            assert_eq!(window, days);
            assert_eq!(limits.0, [days, 0, 0, 255, 255, 255]);
        }
        assert!(Preferences::Explicit([3; 6]).normalize(1).is_none());
        assert_eq!(Preferences::Independent.normalize(30).unwrap().0.0, [0; 6]);
    }
    #[test]
    fn mixed_changes_protect_both_ranges_during_a_save() {
        let active = Scope([30, 0, 0, 255, 255, 30]);
        let edit = active.edit_history(true, 7, true, false).unwrap();
        assert_eq!(edit.action, Edit::Confirm);
        assert_eq!(edit.pending_days, 7);
        assert!(!edit.pending_all);
        assert_eq!(
            active.edit_history(true, 7, true, true).unwrap().action,
            Edit::Expand
        );
        assert_eq!(
            active.edit_history(true, 7, false, false).unwrap().action,
            Edit::Narrow
        );
        assert_eq!(
            active.edit_history(true, 30, false, false).unwrap().action,
            Edit::Unchanged
        );
        for bad in [
            [0; 6],
            [7, 7, 0, 0, 0, 7],
            [30, 0, 0, 255, 255, 0],
            [90, 0, 0, 0, 0, 255],
        ] {
            assert!(Scope(bad).edit_history(true, 7, true, true).is_none());
        }
        assert!(active.edit_history(false, 7, false, true).is_none());
        assert!(active.edit_history(true, 90, false, true).is_none());
    }
}

/// A complete inbound journal cannot resume by requesting another block.
/// A legacy byte counter may be absent, but publication always requires a
/// fresh full-length hash and a live owner after the asynchronous read.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FileRecovery {
    Partial,
    Verify,
    Hold,
    Queue,
    Restart,
    Promote,
    Publish,
}

impl FileRecovery {
    pub fn restore(
        size: i64,
        recorded: i64,
        total: i64,
        received: i64,
        bound: bool,
        sequential: bool,
    ) -> Self {
        if (0..total).contains(&received) {
            return Self::Partial;
        }
        if bound
            && sequential
            && size > 0
            && total > 0
            && received == total
            && (recorded == 0 || recorded == size)
        {
            Self::Verify
        } else {
            Self::Restart
        }
    }

    pub fn schedule(
        current: bool,
        paused: bool,
        active: bool,
        resumed: bool,
        allowed: bool,
    ) -> Self {
        if current && !paused && (!active || resumed) && allowed {
            Self::Queue
        } else {
            Self::Hold
        }
    }

    pub fn finish(size: i64, read: i64, current: bool, cached: bool, matches: bool) -> Self {
        if !current {
            Self::Hold
        } else if size <= 0 || read != size || !matches {
            Self::Restart
        } else if cached {
            Self::Publish
        } else {
            Self::Promote
        }
    }
}

#[test]
fn legacy_bitmap_requires_verification_and_never_blind_publication() {
    use FileRecovery::*;
    for count in [1, 2, 8192, 16384] {
        let restore = |bytes, done| FileRecovery::restore(100, bytes, count, done, true, true);
        assert_eq!(restore(0, count - 1), Partial);
        assert_eq!(restore(0, count), Verify);
        assert_eq!(restore(100, count), Verify);
        assert_eq!(restore(99, count), Restart);
        assert_eq!(restore(100, count + 1), Restart);
        assert_eq!(
            FileRecovery::restore(100, 100, count, count, false, true),
            Restart
        );
        assert_eq!(
            FileRecovery::restore(100, 100, count, count, true, false),
            Restart
        );
    }
}

#[test]
fn stale_or_paused_file_checks_cannot_publish_or_clear_progress() {
    use FileRecovery::*;
    for cached in [false, true] {
        let finish = |read, current, hash| FileRecovery::finish(100, read, current, cached, hash);
        assert_eq!(finish(99, false, false), Hold);
        assert_eq!(finish(100, false, true), Hold);
        assert_eq!(finish(100, true, false), Restart);
        assert_eq!(finish(101, true, true), Restart);
        assert_eq!(
            finish(100, true, true),
            if cached { Publish } else { Promote }
        );
    }
    assert_eq!(FileRecovery::schedule(true, true, false, true, true), Hold);
    assert_eq!(FileRecovery::schedule(true, false, true, false, true), Hold);
    assert_eq!(FileRecovery::schedule(true, false, true, true, false), Hold);
    assert_eq!(FileRecovery::schedule(true, false, true, true, true), Queue);
}
