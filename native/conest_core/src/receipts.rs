//! Pick one receipt envelope for one already authorized peer and chat.
//! The caller retains the queue, message IDs and the live permission checks.

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Selection {
    Idle,
    Urgent(u32),
    Read,
    Delivered(u32),
}

#[derive(Clone, Copy, Debug)]
pub struct Ready {
    pub deliveries: u32,
    pub reads: u32,
    /// Positions in the peer's bounded urgent queue, in insertion order.
    pub urgent: u64,
    /// A read supersedes its own delivery, even for an urgent message.
    pub covered: u64,
}

impl Ready {
    pub fn next(self, batched: bool, limit: u32) -> Option<Selection> {
        if limit == 0
            || self.urgent.count_ones() > self.deliveries
            || self.covered & !self.urgent != 0
            || self.covered.count_ones() > self.reads
        {
            return None;
        }
        let capacity = if batched { limit } else { 1 };
        let urgent = (self.urgent & !self.covered).count_ones();
        Some(if urgent != 0 {
            Selection::Urgent(urgent.min(capacity))
        } else if self.reads != 0 {
            // Read watermarks are always sent one at a time.
            Selection::Read
        } else if self.deliveries != 0 {
            Selection::Delivered(self.deliveries.min(capacity))
        } else {
            Selection::Idle
        })
    }
}

/// Host authentication, sync scope and quota checks stay live until the
/// final handoff. This planner sees only elapsed times and a queue class.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Kind {
    Receipt,
    Control,
    Completion,
    Sync,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Retry {
    Hold,
    Discard,
    Wait,
    Schedule,
    DispatchCompletion,
    Send,
    Rest,
}

#[derive(Clone, Copy, Debug)]
pub struct RetryEntry {
    pub kind: Kind,
    pub attempts: i64,
    pub waited: i64,
    pub delay: i64,
    pub force: bool,
    pub expired: bool,
    pub held: bool,
    pub resting: bool,
}

impl RetryEntry {
    pub fn plan(self) -> Option<Retry> {
        use Retry::*;
        if self.attempts < 0
            || self.delay < 0
            || ((self.expired || self.held) && self.kind != Kind::Sync)
            || (self.resting && self.kind != Kind::Receipt)
        {
            return None;
        }
        // Force bypasses pacing only. A paused category can still expire.
        if self.kind == Kind::Sync {
            if self.expired {
                return Some(Discard);
            }
            if self.held {
                return Some(Hold);
            }
        } else if self.attempts >= 30 {
            return Some(if self.kind == Kind::Receipt {
                Discard
            } else {
                Hold
            });
        }
        if !self.force && self.waited < self.delay {
            return Some(Wait);
        }
        Some(match self.kind {
            Kind::Receipt if self.resting => Rest,
            Kind::Receipt => Schedule,
            Kind::Completion => DispatchCompletion,
            Kind::Control | Kind::Sync => Send,
        })
    }
}

/// Complete only the worker's own failure epoch. Probes preserve the
/// original deadline on failure. Refusal before handoff refunds the attempt.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Settlement {
    pub restore: bool,
    pub recover: bool,
    pub wake: bool,
    pub rest_us: i64,
}

pub fn settle(
    result: u8,
    current: bool,
    probe: bool,
    retry_us: i64,
    maximum_us: i64,
) -> Option<Settlement> {
    if result > 3 || !(1_000_000..=i64::MAX >> 3).contains(&maximum_us) {
        return None;
    }
    let recover = current && result == 0;
    let rest_us = if !current || probe || result == 0 {
        0
    } else if result == 1 {
        maximum_us
    } else {
        let delay = if retry_us == i64::MIN {
            5_000_000
        } else {
            retry_us
        };
        delay.clamp(1_000_000, maximum_us)
    };
    Some(Settlement {
        restore: result == 2,
        recover,
        wake: recover && probe,
        rest_us,
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn concurrent_refusals_never_borrow_a_peers_deadline() {
        let max = 60_000_000;
        let settle = |outcome, current, recovery, retry| {
            super::settle(outcome, current, recovery, retry, max).unwrap()
        };
        let unsent = settle(2, true, false, 1);
        assert!(unsent.restore);
        assert_eq!(unsent.rest_us, 1_000_000);
        assert_eq!(settle(2, true, false, i64::MIN).rest_us, 5_000_000);
        assert_eq!(settle(3, true, false, i64::MAX).rest_us, max);
        assert_eq!(settle(1, true, false, 1).rest_us, max);
        assert_eq!(settle(1, true, true, 1).rest_us, 0);
        assert!(!settle(0, false, true, 1).wake);
        assert!(settle(0, true, true, 1).wake);
        assert_eq!(settle(2, false, false, 1).rest_us, 0);
    }

    #[test]
    fn force_never_retires_control_content_or_bypasses_sync_and_route_holds() {
        use super::{Kind::*, Retry::*, RetryEntry};
        let row = RetryEntry {
            kind: Receipt,
            attempts: 29,
            waited: 0,
            delay: 1,
            force: true,
            expired: false,
            held: false,
            resting: false,
        };
        assert_eq!(row.plan(), Some(Schedule));
        assert_eq!(
            RetryEntry {
                force: false,
                ..row
            }
            .plan(),
            Some(Wait)
        );
        assert_eq!(
            RetryEntry {
                resting: true,
                ..row
            }
            .plan(),
            Some(Rest)
        );
        assert_eq!(
            RetryEntry {
                attempts: 30,
                ..row
            }
            .plan(),
            Some(Discard)
        );
        assert_eq!(
            RetryEntry {
                kind: Control,
                attempts: 30,
                ..row
            }
            .plan(),
            Some(Hold)
        );
        assert_eq!(
            RetryEntry {
                kind: Completion,
                ..row
            }
            .plan(),
            Some(DispatchCompletion)
        );
        let sync = RetryEntry {
            kind: Sync,
            attempts: 300,
            ..row
        };
        assert_eq!(sync.plan(), Some(Send));
        assert_eq!(RetryEntry { held: true, ..sync }.plan(), Some(Hold));
        assert_eq!(
            RetryEntry {
                held: true,
                expired: true,
                ..sync
            }
            .plan(),
            Some(Discard)
        );
        assert_eq!(
            RetryEntry {
                resting: true,
                ..sync
            }
            .plan(),
            None
        );
    }

    use super::{Ready, Selection::*};

    fn ready(deliveries: u32, reads: u32, urgent: u64, covered: u64) -> Ready {
        Ready {
            deliveries,
            reads,
            urgent,
            covered,
        }
    }

    #[test]
    fn precedence_is_urgent_then_read_then_ordinary() {
        let high = 1 << 63;
        assert_eq!(ready(80, 2, high | 1, 1).next(true, 32), Some(Urgent(1)));
        assert_eq!(ready(80, 2, high | 1, high | 1).next(true, 32), Some(Read));
        assert_eq!(ready(80, 0, 0, 0).next(true, 32), Some(Delivered(32)));
        assert_eq!(ready(0, 0, 0, 0).next(true, 32), Some(Idle));
    }

    #[test]
    fn old_peers_stay_single_and_read_marks_never_batch() {
        assert_eq!(ready(200, 0, u64::MAX, 0).next(false, 32), Some(Urgent(1)));
        assert_eq!(ready(200, 0, u64::MAX, 0).next(true, 32), Some(Urgent(32)));
        assert_eq!(ready(200, 0, 0, 0).next(false, 32), Some(Delivered(1)));
        assert_eq!(ready(80, 0, 0, 0).next(true, 100), Some(Delivered(80)));
        assert_eq!(ready(0, 9, 0, 0).next(true, 100), Some(Read));
    }

    #[test]
    fn malformed_counts_and_masks_never_dispatch() {
        assert_eq!(ready(1, 0, 3, 0).next(true, 32), None);
        assert_eq!(ready(4, 1, 1, 2).next(true, 32), None);
        assert_eq!(ready(4, 1, 3, 3).next(true, 32), None);
        assert_eq!(ready(1, 0, 0, 0).next(true, 0), None);
    }
}

/// The two coordinates belong to one authenticated read. Taking maxima
/// separately invents a receipt that may never have existed.
pub const READ_LIMIT: usize = 8;
pub type ReadPoint = [i64; 2];

pub fn read_covers(points: &[ReadPoint], delivery: ReadPoint) -> bool {
    points
        .iter()
        .any(|at| at[0] >= delivery[0] && at[1] >= delivery[1])
}

/// Keep only genuine, non-dominated observations in arrival order. If a
/// peer sends many mutually unordered readings, discard the oldest. Losing
/// evidence can leave an old delivery unconfirmed but never fabricates a read.
pub fn record_read(
    rows: &mut [ReadPoint; READ_LIMIT],
    used: usize,
    incoming: ReadPoint,
) -> Option<usize> {
    let current = rows.get(..used)?;
    if read_covers(current, incoming) {
        return Some(used);
    }
    let mut kept = 0;
    for i in 0..used {
        let row = rows[i];
        if row[0] > incoming[0] || row[1] > incoming[1] {
            rows[kept] = row;
            kept += 1;
        }
    }
    if kept == READ_LIMIT {
        rows.copy_within(1..READ_LIMIT, 0);
        kept -= 1;
    }
    rows[kept] = incoming;
    Some(kept + 1)
}

#[cfg(test)]
mod read_tests {
    use super::*;

    #[test]
    fn coverage_requires_both_bounds_on_the_same_receipt() {
        for pair in [[[100, 8], [80, 10]], [[80, 10], [100, 8]]] {
            let mut rows = [[0; 2]; READ_LIMIT];
            assert_eq!(record_read(&mut rows, 0, pair[0]), Some(1));
            assert_eq!(record_read(&mut rows, 1, pair[1]), Some(2));
            assert!(read_covers(&rows[..2], [100, 8]));
            assert!(read_covers(&rows[..2], [70, 10]));
            assert!(!read_covers(&rows[..2], [90, 9]));
            assert_eq!(record_read(&mut rows, 2, [75, 9]), Some(2));
            assert_eq!(record_read(&mut rows, 2, [100, 10]), Some(1));
            assert!(read_covers(&rows[..1], [90, 9]));
            assert_eq!(record_read(&mut rows, 1, [100, 10]), Some(1));
        }
    }

    #[test]
    fn bounded_evidence_forgets_only_real_pairs() {
        let mut rows = [[0; 2]; READ_LIMIT];
        let mut count = 0;
        for i in 0..50 {
            count = record_read(&mut rows, count, [i, -i]).unwrap();
        }
        assert_eq!(count, READ_LIMIT);
        assert_eq!(rows[0], [42, -42]);
        assert!(!read_covers(&rows, [41, -41]));
        assert!(!read_covers(&rows, [49, -42]));
        assert_eq!(record_read(&mut rows, count + 1, [0, 0]), None);
    }
}

/// Retry intervals apply to one recipient, never the aggregate state of a
/// group row. Only a recipient with positive delivery evidence can help.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TextRetry {
    Hold,
    Send,
    Assist,
}

pub fn text_retry(
    state: u8,
    attempts: i64,
    elapsed_us: i64,
    handed_off: bool,
    force: bool,
) -> Option<TextRetry> {
    use TextRetry::*;
    if attempts < 0 {
        return None;
    }
    // Same state codes as the conversation delivery ABI.
    let (base, cap) = match state {
        0 => (5, 60),
        1 | 2 if handed_off && attempts <= 1 => (8, 300),
        1 | 2 => (15, 300),
        3 | 4 => return Some(Assist),
        5 | 6 => return Some(Hold),
        _ => return None,
    };
    let seconds = (base << (attempts - 1).clamp(0, 6)).min(cap);
    Some(if force || elapsed_us >= i64::from(seconds) * 1_000_000 {
        Send
    } else {
        Hold
    })
}

/// A repeated copy of the exact ciphertext may have arrived via a route
/// the last receipt omitted. Pace known routes, collect new ones together
/// and bound the number of timers even during a route change.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DuplicateReceipt {
    Hold,
    Send,
    Pending,
    Defer,
    Saver,
}

#[derive(Clone, Copy, Debug)]
pub struct DuplicateArrival {
    pub last_us: Option<i64>,
    pub unreported: bool,
    pub new_copy: bool,
    pub pending: bool,
    pub saver: bool,
    pub timers: u16,
}

impl DuplicateArrival {
    pub fn plan(self) -> Option<DuplicateReceipt> {
        use DuplicateReceipt::*;
        if self.timers > 256
            || (self.pending && self.timers == 0)
            || (self.new_copy && !self.unreported)
        {
            return None;
        }
        Some(
            if !self.unreported && self.last_us.is_some_and(|us| us < 10_000_000) {
                Hold
            } else if self.pending {
                Pending
            } else if !self.new_copy || self.timers == 256 {
                Send
            } else if self.saver {
                Saver
            } else {
                Defer
            },
        )
    }
}

#[cfg(test)]
mod text_tests {
    use super::*;

    #[test]
    fn per_peer_backoff_caps_before_time_conversion() {
        use TextRetry::*;
        for (state, attempts, route, seconds) in [
            (0, 0, true, 5),
            (0, 2, true, 10),
            (0, 5, true, 60),
            (1, 0, false, 15),
            (1, 1, true, 8),
            (2, 1, true, 8),
            (2, 2, true, 30),
            (2, i64::MAX, true, 300),
        ] {
            let at = seconds * 1_000_000;
            assert_eq!(
                text_retry(state, attempts, at - 1, route, false),
                Some(Hold)
            );
            assert_eq!(text_retry(state, attempts, at, route, false), Some(Send));
            assert_eq!(text_retry(state, attempts, -1, route, true), Some(Send));
        }
    }

    #[test]
    fn force_never_resurrects_final_states_or_recruits_unproven_peers() {
        for force in [true, false] {
            for state in 3..=6 {
                let expected = if state < 5 {
                    TextRetry::Assist
                } else {
                    TextRetry::Hold
                };
                assert_eq!(text_retry(state, 1, i64::MAX, true, force), Some(expected));
            }
        }
        assert_eq!(text_retry(7, 0, 0, false, true), None);
        assert_eq!(text_retry(0, -1, 0, true, true), None);
    }

    #[test]
    fn unreported_routes_coalesce_inside_the_duplicate_window() {
        use DuplicateReceipt::*;
        let mut row = DuplicateArrival {
            last_us: Some(-1),
            unreported: false,
            new_copy: false,
            pending: false,
            saver: false,
            timers: 0,
        };
        assert_eq!(row.plan(), Some(Hold));
        row.last_us = Some(10_000_000);
        assert_eq!(row.plan(), Some(Send));
        row.last_us = Some(0);
        row.unreported = true;
        assert_eq!(row.plan(), Some(Send));
        row.new_copy = true;
        assert_eq!(row.plan(), Some(Defer));
        row.saver = true;
        assert_eq!(row.plan(), Some(Saver));
        row.pending = true;
        assert_eq!(row.plan(), None);
        row.timers = 256;
        assert_eq!(row.plan(), Some(Pending));
        row.pending = false;
        assert_eq!(row.plan(), Some(Send));
        row.timers = 257;
        assert_eq!(row.plan(), None);
    }
}

/// A removed member may receive only the departure they were owed. A
/// legacy ticket without a proof id cannot follow later roster changes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MembershipAction {
    Hold,
    Retire,
    Current,
    SignedDeparture,
}

#[derive(Clone, Copy, Debug)]
pub struct MembershipTicket {
    pub queued_version: i64,
    pub live_version: Option<i64>,
    pub attempts: i64,
    pub elapsed_us: i64,
    pub active: bool,
    pub departing: bool,
    pub pinned: bool,
    pub blocked: bool,
    pub force: bool,
}

impl MembershipTicket {
    pub fn plan(self) -> Option<MembershipAction> {
        use MembershipAction::*;
        if self.attempts < 0 || self.queued_version < 0 || (self.active && self.departing) {
            return None;
        }
        let Some(live) = self.live_version else {
            return Some(Retire);
        };
        if live < self.queued_version {
            return Some(Hold);
        }
        if !self.active && (!self.departing || !self.pinned && live != self.queued_version) {
            return Some(Retire);
        }
        let minimum_us = if self.attempts <= 1 {
            5_000_000
        } else {
            15_000_000
        };
        Some(
            if self.blocked || self.attempts >= 50 || (!self.force && self.elapsed_us < minimum_us)
            {
                Hold
            } else if self.departing && self.pinned {
                SignedDeparture
            } else {
                Current
            },
        )
    }
}

/// A receipt must refer to the current send. Fresh updates of the same
/// membership version may carry a profile refresh with a new message id.
pub fn membership_change(previous: Option<i64>, incoming: i64, ack: bool, exact: bool) -> bool {
    if incoming < 0 || previous.is_some_and(|version| version < 0) {
        return false;
    }
    if ack {
        exact && previous == Some(incoming)
    } else {
        previous.is_none_or(|version| incoming >= version)
    }
}

#[cfg(test)]
mod membership_tests {
    use super::{MembershipAction::*, MembershipTicket, membership_change};

    fn ticket() -> MembershipTicket {
        MembershipTicket {
            queued_version: 2,
            live_version: Some(2),
            attempts: 1,
            elapsed_us: 5_000_000,
            active: true,
            departing: false,
            pinned: false,
            blocked: false,
            force: false,
        }
    }

    #[test]
    fn only_a_current_member_can_receive_a_newer_roster() {
        let mut row = ticket();
        row.live_version = Some(3);
        assert_eq!(row.plan(), Some(Current));
        row.active = false;
        row.departing = true;
        assert_eq!(row.plan(), Some(Retire));
        row.live_version = Some(2);
        assert_eq!(row.plan(), Some(Current));
        row.pinned = true;
        assert_eq!(row.plan(), Some(SignedDeparture));
        row.live_version = Some(3);
        assert_eq!(row.plan(), Some(SignedDeparture));
        row.live_version = Some(1);
        assert_eq!(row.plan(), Some(Hold));
        row.live_version = None;
        assert_eq!(row.plan(), Some(Retire));
    }

    #[test]
    fn force_never_resurrects_a_retired_or_blocked_grant() {
        let mut row = ticket();
        row.elapsed_us -= 1;
        assert_eq!(row.plan(), Some(Hold));
        row.attempts = 2;
        row.elapsed_us = 14_999_999;
        assert_eq!(row.plan(), Some(Hold));
        row.elapsed_us += 1;
        assert_eq!(row.plan(), Some(Current));
        row.force = true;
        row.elapsed_us = -1;
        assert_eq!(row.plan(), Some(Current));
        row.blocked = true;
        assert_eq!(row.plan(), Some(Hold));
        row.blocked = false;
        row.attempts = 50;
        assert_eq!(row.plan(), Some(Hold));
        row.active = false;
        assert_eq!(row.plan(), Some(Retire));
    }

    #[test]
    fn stopped_send_cannot_remove_a_replacement() {
        assert!(membership_change(None, 1, false, false));
        assert!(membership_change(Some(2), 2, false, false));
        assert!(!membership_change(Some(3), 2, false, false));
        assert!(!membership_change(Some(2), 2, true, false));
        assert!(!membership_change(Some(3), 2, true, true));
        assert!(membership_change(Some(3), 3, true, true));
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GroupAccess {
    Hidden,
    History,
    Member,
    Gateway,
}

/// A local removal survives a profile refresh, an invitation replay or a
/// mirrored roster. Only a newer, authenticated membership admitting this
/// device can reopen the chat. A gateway cannot stand in for a suppressed
/// member of a signed account.
#[derive(Debug, Clone, Copy)]
pub struct GroupView {
    pub hidden: bool,
    pub dissolved: bool,
    pub removed: bool,
    pub active: bool,
    pub account: bool,
    pub gateway_member: bool,
    pub gateway_linked: bool,
    pub newer_membership: bool,
}

impl GroupView {
    pub fn access(self) -> GroupAccess {
        let eligible = !self.dissolved && !self.removed;
        let member = eligible && self.active;
        if self.hidden && !(member && self.newer_membership) {
            GroupAccess::Hidden
        } else if member {
            GroupAccess::Member
        } else if eligible && !self.account && self.gateway_member && self.gateway_linked {
            GroupAccess::Gateway
        } else {
            GroupAccess::History
        }
    }
}

#[test]
fn gateway_does_not_override_departure_or_restore_local_history() {
    use GroupAccess::*;
    let mut group = GroupView {
        hidden: false,
        dissolved: false,
        removed: false,
        active: false,
        account: false,
        gateway_member: true,
        gateway_linked: true,
        newer_membership: false,
    };
    assert_eq!(group.access(), Gateway);
    group.account = true;
    assert_eq!(group.access(), History);
    group.active = true;
    assert_eq!(group.access(), Member);
    group.hidden = true;
    assert_eq!(group.access(), Hidden);
    group.newer_membership = true;
    assert_eq!(group.access(), Member);
    group.removed = true;
    assert_eq!(group.access(), Hidden);
    group.removed = false;
    group.dissolved = true;
    assert_eq!(group.access(), Hidden);
    group.hidden = false;
    assert_eq!(group.access(), History);
}

/// Admission scans newest first. After a sender overflows, none of its
/// older entries may displace a newer one. Another sender can still fit.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ParkedAction {
    Retain,
    Retire,
    SenderFull,
    QueueFull,
}

pub fn parked_action(
    bytes: i64,
    age_us: i64,
    replays: i64,
    sender_bytes: i64,
    total_bytes: i64,
) -> Option<ParkedAction> {
    use ParkedAction::*;
    const SENDER_LIMIT: i64 = 256 * 1024;
    const TOTAL_LIMIT: i64 = 2 * 1024 * 1024;
    if !(0..=TOTAL_LIMIT).contains(&total_bytes)
        || !(0..=SENDER_LIMIT.min(total_bytes)).contains(&sender_bytes)
    {
        return None;
    }
    Some(
        if !(1..=64 * 1024).contains(&bytes)
            || !(0..3).contains(&replays)
            || age_us >= 86_400_000_000
        {
            Retire
        } else if sender_bytes + bytes > SENDER_LIMIT {
            SenderFull
        } else if total_bytes + bytes > TOTAL_LIMIT {
            QueueFull
        } else {
            Retain
        },
    )
}

#[cfg(test)]
mod parked_tests {
    use super::{ParkedAction::*, parked_action as plan};

    #[test]
    fn exact_boundaries_and_negative_age() {
        assert_eq!(plan(65_536, -1, 2, 196_608, 2_031_616), Some(Retain));
        assert_eq!(plan(65_537, 1, 0, 0, 0), Some(Retire));
        assert_eq!(plan(1, 86_399_999_999, 2, 0, 0), Some(Retain));
        assert_eq!(plan(1, 86_400_000_000, 0, 0, 0), Some(Retire));
        assert_eq!(plan(1, 0, 3, 0, 0), Some(Retire));
        assert_eq!(plan(1, 0, -1, 0, 0), Some(Retire));
        assert_eq!(plan(i64::MAX, 0, 0, 0, 0), Some(Retire));
    }

    #[test]
    fn sender_first_then_whole_queue() {
        assert_eq!(plan(1, 0, 0, 262_144, 2_097_152), Some(SenderFull));
        assert_eq!(plan(1, 0, 0, 0, 2_097_152), Some(QueueFull));
        assert_eq!(plan(1, 0, 0, 1, 0), None);
        assert_eq!(plan(1, 0, 0, -1, 0), None);
        assert_eq!(plan(1, 0, 0, 0, i64::MAX), None);
    }
}

/// A departure is a request from the member, never authority to choose
/// the next version. A signed admission can survive unrelated changes
/// without authorizing removal of a new admission of that same device.
pub fn group_departure(flags: u8, current: i64, claimed: i64) -> u8 {
    if flags & 1 == 0 || flags & 2 != 0 || current < 1 || current == i64::MAX {
        return 0;
    }
    let signed = flags & 4 != 0;
    let bound = flags & 8 != 0;
    let matches = flags & 16 != 0;
    if bound != matches {
        return 0;
    }
    // A queued local leave is for this exact departed view.
    if flags & 32 != 0 {
        return if flags & 64 != 0 && current == claimed && bound {
            3
        } else {
            0
        };
    }
    if flags & 64 != 0 {
        return 0;
    }
    // Only the signed owner may act in an account group. Its coordinator
    // chooses the next version from the signed head.
    if signed {
        return if flags & 128 != 0 { 2 } else { 0 };
    }
    // Legacy envelopes can omit a revision. An unbound numbered notice
    // applies only to the roster from which the sender departed.
    u8::from(bound || claimed == -1 || claimed == current + 1)
}

#[test]
fn leave_does_not_assign_a_revision_or_cross_admissions() {
    assert_eq!(group_departure(1, 3, 4), 1);
    assert_eq!(group_departure(1, 3, -1), 1);
    assert_eq!(group_departure(1, 3, 3), 0);
    assert_eq!(group_departure(1, 3, 1 << 52), 0);
    assert_eq!(group_departure(3, 3, 4), 0);
    assert_eq!(group_departure(25, 4, 3), 1);
    assert_eq!(group_departure(9, 4, 5), 0);
    assert_eq!(group_departure(5, 4, 5), 0);
    assert_eq!(group_departure(133, 4, 1 << 52), 2);
    assert_eq!(group_departure(141, 4, 5), 0);
    assert_eq!(group_departure(1, i64::MAX, 1), 0);
    assert_eq!(group_departure(121, 3, 3), 3);
    assert_eq!(group_departure(121, 4, 3), 0);
    assert_eq!(group_departure(97, 3, 3), 0);
    assert_eq!(group_departure(57, 3, 3), 0);
}
