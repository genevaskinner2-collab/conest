//! Local conversation search. The host applies its deployed Unicode
//! lowercasing before packing borrowed UTF-16 slices. No profile state,
//! searchable strings or result handles survive the call.

pub const MAX_TERMS: usize = 32;
pub const MAX_QUERY: usize = 2048;
pub const MAX_ROWS: usize = 63;
pub const MAX_TEXT: usize = 16 * 1024;

/// Prefix lengths bound work on repetitive text without allocating a table
/// for every message. The same term is searched across all remaining rows.
fn prefixes(term: &[u16], table: &mut [u16]) {
    table[0] = 0;
    let mut matched = 0;
    for i in 1..term.len() {
        while matched > 0 && term[i] != term[matched] {
            matched = table[matched - 1] as usize;
        }
        if term[i] == term[matched] {
            matched += 1;
        }
        table[i] = matched as u16;
    }
}

fn contains(text: &[u16], term: &[u16], table: &[u16]) -> bool {
    if text.len() < term.len() {
        return false;
    }
    if term.len() == 1 {
        return text.contains(&term[0]);
    }
    let mut matched = 0;
    for &unit in text {
        while matched > 0 && term[matched] != unit {
            matched = table[matched - 1] as usize;
        }
        if term[matched] == unit {
            matched += 1;
            if matched == term.len() {
                return true;
            }
        }
    }
    false
}

/// Terminal offsets describe the terms followed by individual messages.
/// Bit i identifies row i, so neither the original order nor repeats change.
pub fn search(units: &[u16], ends: &[u32], terms: usize) -> Option<u64> {
    let count = ends.len().checked_sub(terms)?;
    if !(1..=MAX_TERMS).contains(&terms)
        || !(1..=MAX_ROWS).contains(&count)
        || units.len() > MAX_QUERY + MAX_TEXT
        || ends[0] == 0
        || !ends.is_sorted()
        || ends[..terms].windows(2).any(|p| p[0] == p[1])
        || ends[ends.len() - 1] as usize != units.len()
    {
        return None;
    }
    let query = ends[terms - 1] as usize;
    if query > MAX_QUERY || units.len() - query > MAX_TEXT {
        return None;
    }
    let field = |i: usize| {
        let start = if i == 0 { 0 } else { ends[i - 1] as usize };
        &units[start..ends[i] as usize]
    };
    let mut table = [0; MAX_QUERY];
    let mut hits = (1_u64 << count) - 1;
    for n in 0..terms {
        let term = field(n);
        prefixes(term, &mut table);
        let mut pending = hits;
        while pending != 0 {
            let row = pending.trailing_zeros() as usize;
            pending &= pending - 1;
            if !contains(field(terms + row), term, &table) {
                hits &= !(1_u64 << row);
            }
        }
        if hits == 0 {
            break;
        }
    }
    Some(hits)
}

/// Compact, caller-owned summary of an immutable or transient conversation.
/// Row positions are one-based so an all-zero state starts a fresh scan.
pub const PREVIEW_BATCH: usize = 512;
pub const PREVIEW_FIELDS: usize = 6;
pub const PREVIEW_STRIDE: usize = 3;
pub const NO_ARRIVAL: i64 = i64::MIN;
const UNORDERED: i64 = 1;
const TIED_MAX: i64 = 2;

#[derive(Debug, PartialEq, Eq)]
pub enum Preview {
    Summary([i64; PREVIEW_FIELDS]),
    /// Equal group keys need exact author/sequence/id comparison. Mixed
    /// legacy and journal histories need the deployed timeline comparator.
    FullComparison,
}

/// Input triples are ordering kind (hidden/direct/legacy/journal), sort
/// key and local arrival time. Suppressed arrivals never mark a row unread.
/// No message content, authors, identifiers or conversation handles cross.
pub fn preview(
    rows: &[[i64; PREVIEW_STRIDE]],
    read_through: i64,
    state: [i64; PREVIEW_FIELDS],
) -> Option<Preview> {
    let [
        mut seen,
        mut last,
        mut top,
        mut unread,
        mut first,
        mut flags,
    ] = state;
    let mut kind = flags >> 2;
    if rows.is_empty()
        || rows.len() > PREVIEW_BATCH
        || !(0..=i32::MAX as i64 - rows.len() as i64).contains(&seen)
        || !(0..=seen).contains(&last)
        || !(0..=seen).contains(&unread)
        || !(0..=seen).contains(&first)
        || (unread == 0) != (first == 0)
        || !(0..=3).contains(&kind)
        || (last == 0) != (kind == 0)
    {
        return None;
    }
    for &[row_kind, key, arrived] in rows {
        seen += 1;
        if row_kind == 0 {
            flags |= UNORDERED;
            continue;
        }
        if !(1..=3).contains(&row_kind) {
            return None;
        }
        if kind == 0 {
            kind = row_kind;
            flags |= kind << 2;
        } else if kind != row_kind || (kind != 1 && key == top) {
            return Some(Preview::FullComparison);
        }
        if arrived > read_through {
            unread += 1;
            if first == 0 {
                first = seen;
            }
        }
        if last == 0 || key > top {
            last = seen;
            top = key;
            flags &= !TIED_MAX;
        } else {
            flags |= UNORDERED;
            if key == top {
                flags |= TIED_MAX;
            }
        }
    }
    Some(Preview::Summary([seen, last, top, unread, first, flags]))
}

#[derive(Debug, PartialEq, Eq)]
pub enum PreviewStep {
    Compare,
    Append { latest: bool, unread: bool },
}

/// The caller proved an unchanged immutable prefix with a unique maximum.
/// Its maximum is sufficient to continue the same ordering and read rules.
/// A tie may reorder the deployed unstable timeline, so recompute exactly.
pub fn advance_preview(
    last_kind: i64,
    last_key: i64,
    next: [i64; PREVIEW_STRIDE],
    read_through: i64,
) -> Option<PreviewStep> {
    if !(0..=3).contains(&last_kind) {
        return None;
    }
    let previous = i64::from(last_kind != 0);
    let initial = [previous, previous, last_key, 0, 0, last_kind << 2];
    let step = match preview(&[next], read_through, initial)? {
        Preview::Summary([seen, last, _, unread, _, flags]) if flags & TIED_MAX == 0 => {
            PreviewStep::Append {
                latest: seen == last,
                unread: unread == 1,
            }
        }
        _ => PreviewStep::Compare,
    };
    Some(step)
}

// Stable codes shared with the host's delivery adapter.
const PENDING: u8 = 0;
const LOCAL: u8 = 1;
const RELAYED: u8 = 2;
pub(crate) const DELIVERED: u8 = 3;
pub(crate) const READ: u8 = 4;
pub(crate) const CANCELED: u8 = 5;
pub(crate) const FAILED: u8 = 6;
pub const UNCHANGED: u8 = 7;

const GROUP: u8 = 1;
const THROUGH: u8 = 2;
const OTHER: u8 = 4;
const FILE: u8 = 8;
const COVERED: u8 = 16;

/// A direct update can carry new transport details even at the same state.
/// A group receipt can cross a later read watermark. Reads of *other*
/// messages or files require delivery evidence, preserving retries.
pub fn transition(current: u8, requested: u8, flags: u8) -> Option<u8> {
    let group = flags & GROUP != 0;
    let through = flags & THROUGH != 0;
    if current > FAILED
        || requested > FAILED
        || flags >= 32
        || (through && (group || requested != READ))
        || (!group && flags & COVERED != 0)
        || (!group && !through && flags != 0)
    {
        return None;
    }
    let next = if requested == DELIVERED && flags & COVERED != 0 {
        READ
    } else {
        requested
    };
    let needs_delivery = flags & OTHER != 0 || (flags & FILE != 0 && requested == READ);
    if current == READ
        || (through && matches!(current, CANCELED | FAILED))
        || (needs_delivery && current != DELIVERED)
        || (current == DELIVERED && !matches!(next, DELIVERED | READ))
    {
        return Some(UNCHANGED);
    }
    Some(next)
}

/// The host folds account devices before presenting distinct state bits.
pub fn aggregate(mask: u8) -> Option<u8> {
    if mask >= 1 << (FAILED + 1) {
        return None;
    }
    if mask == 0 {
        return Some(DELIVERED);
    }
    let active = mask & !(1 << CANCELED);
    if active == 0 {
        return Some(FAILED);
    }
    if active == 1 << READ {
        return Some(READ);
    }
    if active & !((1 << READ) | (1 << DELIVERED)) == 0 {
        return Some(DELIVERED);
    }
    for state in [PENDING, RELAYED, LOCAL] {
        if active & (1 << state) != 0 {
            return Some(state);
        }
    }
    Some(PENDING)
}

pub const DELIVERY_BATCH: usize = 512;
const OUTBOUND: u8 = 8;
const PLAIN_MATRIX: u8 = 16;

/// Select read transitions in one history page, compacting local ordinals
/// over the fact words. Each row describes the reader's own state (7 when
/// absent), direction, attachment, target identity and position relative
/// to the first target's creation time. No chronological sort is assumed.
pub fn read_rows(rows: &mut [u16], group: bool) -> Option<usize> {
    const ATTACHED: u16 = 16;
    const TARGET: u16 = 32;
    const LATER: u16 = 64;
    if !(1..=DELIVERY_BATCH).contains(&rows.len()) {
        return None;
    }
    let mut count = 0;
    for i in 0..rows.len() {
        let fact = rows[i];
        if fact > 127 {
            return None;
        }
        let state = (fact & 7) as u8;
        let other = fact & TARGET == 0;
        // The group path matches the target ID first, even in an older
        // history with repeated IDs. Direct reads always obey the cutoff.
        if fact & u16::from(OUTBOUND) == 0
            || state == UNCHANGED
            || (fact & LATER != 0 && (!group || other))
        {
            continue;
        }
        let mut flags = if group { GROUP } else { THROUGH };
        if other {
            flags |= OTHER;
        }
        if fact & ATTACHED != 0 {
            flags |= FILE;
        }
        if transition(state, READ, flags)? == READ {
            rows[count] = i as u16;
            count += 1;
        }
    }
    Some(count)
}

#[cfg(test)]
mod read_rows_tests {
    use super::*;

    #[test]
    fn pending_files_and_unconfirmed_earlier_rows_still_need_delivery() {
        // Delivered, pending, outbound target, pending file target,
        // delivered file target, inbound, already read, missing recipient.
        let mut rows = [11, 8, 40, 56, 59, 35, 44, 47];
        assert_eq!(read_rows(&mut rows, false), Some(3));
        assert_eq!(&rows[..3], &[0, 2, 4]);
    }

    #[test]
    fn mixed_history_preserves_target_and_recipient_specific_rules() {
        let mut direct = [75, 43, 107, 45, 46, 11];
        let mut group = direct;
        assert_eq!(read_rows(&mut direct, false), Some(2));
        assert_eq!(&direct[..2], &[1, 5]);
        assert_eq!(read_rows(&mut group, true), Some(5));
        assert_eq!(&group[..5], &[1, 2, 3, 4, 5]);
    }

    #[test]
    fn page_limits_and_the_highest_ordinal_are_checked() {
        let mut rows = [11; DELIVERY_BATCH];
        assert_eq!(read_rows(&mut rows, true), Some(DELIVERY_BATCH));
        assert_eq!(rows.last().copied(), Some(511));
        assert_eq!(read_rows(&mut [], false), None);
        assert_eq!(read_rows(&mut [11; DELIVERY_BATCH + 1], false), None);
        assert_eq!(read_rows(&mut [11, 128], true), None);
    }
}

fn contribution(fact: u8) -> Option<(i64, i64)> {
    let state = fact & 7;
    if state > FAILED || fact >= 32 {
        return None;
    }
    let outbound = fact & OUTBOUND != 0;
    Some((
        i64::from(outbound && state == PENDING),
        i64::from(outbound && state <= RELAYED && fact & PLAIN_MATRIX == 0),
    ))
}

/// Fold a bounded batch, or update a cached immutable history by replacing
/// or appending one fact. Each counter occupies one nonnegative i32.
pub fn delivery(rows: &[u8], previous: i64, removed: i32, added: i32) -> Option<i64> {
    let mut pending = previous >> 32;
    let mut awaiting = previous & 0xffff_ffff;
    let valid = 0..=i64::from(i32::MAX);
    if !valid.contains(&pending) || !valid.contains(&awaiting) || rows.len() > DELIVERY_BATCH {
        return None;
    }
    if rows.is_empty() {
        if removed != -1 {
            let (p, a) = contribution(u8::try_from(removed).ok()?)?;
            pending -= p;
            awaiting -= a;
            if pending < 0 || awaiting < 0 {
                return None;
            }
        }
        let (p, a) = contribution(u8::try_from(added).ok()?)?;
        pending += p;
        awaiting += a;
    } else {
        if removed != -1 || added != -1 {
            return None;
        }
        for &fact in rows {
            let (p, a) = contribution(fact)?;
            pending += p;
            awaiting += a;
        }
    }
    (valid.contains(&pending) && valid.contains(&awaiting)).then_some((pending << 32) | awaiting)
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReceiptAction {
    Reject,
    Control,
    PriorOnly,
    Record,
}

/// Only a direct primary acknowledgement may refer to a non-message
/// control, such as a call signal. Group entries must have a per-recipient
/// state and still belong to an active member. Direct attachment completion
/// has its own protocol. A group file's delivery ACK confirms its download.
pub fn admit_receipt(flags: u8, state: u8) -> ReceiptAction {
    use ReceiptAction::*;
    let group = flags & 1 != 0;
    let primary = flags & 2 != 0;
    let read = flags & 4 != 0;
    let bound = flags & 8 != 0;
    let known = flags & 16 != 0;
    let outbound = flags & 32 != 0;
    let file = flags & 64 != 0;
    if flags >= 128 || (read && !primary) {
        return Reject;
    }
    if !known {
        return if bound && !group && primary && !read && !file && !outbound && state == UNCHANGED {
            Control
        } else {
            Reject
        };
    }
    if !bound || !outbound || state > FAILED {
        return Reject;
    }
    if file {
        if !group && !read {
            return Reject;
        }
        if read
            && if group {
                state <= RELAYED
            } else {
                !matches!(state, DELIVERED | READ)
            }
        {
            return PriorOnly;
        }
    }
    Record
}

/// One primary ID plus at most 64 inspected additional IDs. The primary
/// may already be included in that list, as on current senders.
pub const MAX_DELIVERIES: usize = 65;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum ReceiptDelivery {
    Reject,
    Control,
    Preserve,
    Settle,
    Delivered,
    Read,
}

/// A delivered envelope never advances a whole read boundary. Each row
/// has independent evidence from that reader about a prior read and its
/// arrival time. Retain the scalar semantics for attempts already settled
/// by a later direct read and for incomplete or failed files.
pub fn delivered_batch(rows: &mut [u8], group: bool, bound: bool) -> bool {
    if !(1..=MAX_DELIVERIES).contains(&rows.len()) || rows.iter().any(|&row| row > 127) {
        return false;
    }
    for (index, row) in rows.iter_mut().enumerate() {
        let current = *row & 7;
        let flags = u8::from(group)
            | (u8::from(index == 0) << 1)
            | (u8::from(bound) << 3)
            | ((*row & 56) << 1); // known, outbound, file
        let covered = *row & 64 != 0;
        *row = match admit_receipt(flags, current) {
            ReceiptAction::Reject | ReceiptAction::PriorOnly => ReceiptDelivery::Reject,
            ReceiptAction::Control => ReceiptDelivery::Control,
            ReceiptAction::Record => {
                let change = if group {
                    let file = if *row & 32 != 0 { FILE } else { 0 };
                    transition(
                        current,
                        DELIVERED,
                        GROUP | file | if covered { COVERED } else { 0 },
                    )
                } else if covered {
                    transition(current, READ, THROUGH)
                } else {
                    transition(current, DELIVERED, 0)
                };
                match change {
                    Some(DELIVERED) => ReceiptDelivery::Delivered,
                    Some(READ) => ReceiptDelivery::Read,
                    Some(UNCHANGED) if !group && !covered => ReceiptDelivery::Settle,
                    Some(UNCHANGED) => ReceiptDelivery::Preserve,
                    _ => return false,
                }
            }
        } as u8;
    }
    true
}

#[cfg(test)]
mod delivered_tests {
    use super::*;
    use ReceiptDelivery::*;

    fn plan(mut rows: Vec<u8>, group: bool, bound: bool) -> Vec<u8> {
        assert!(delivered_batch(&mut rows, group, bound));
        rows
    }

    #[test]
    fn direct_controls_must_be_primary_and_direct_files_require_completion() {
        let rows = vec![7, 7, 24, 56, 88, 8, 24 | READ, 88 | READ, 88 | FAILED];
        let expected = [
            Control, Reject, Delivered, Reject, Read, Reject, Settle, Preserve, Preserve,
        ];
        assert_eq!(plan(rows.clone(), false, true), expected.map(|a| a as u8));
        assert_eq!(plan(rows, false, false), [Reject as u8; 9]);
    }

    #[test]
    fn group_receipts_require_member_state_and_do_not_confuse_files_with_text() {
        let rows = vec![
            7,
            24 | UNCHANGED,
            24,
            56,
            120,
            8,
            24 | READ,
            88 | READ,
            88 | FAILED,
        ];
        let expected = [
            Reject, Reject, Delivered, Delivered, Read, Reject, Preserve, Preserve, Read,
        ];
        assert_eq!(plan(rows.clone(), true, true), expected.map(|a| a as u8));
        assert_eq!(plan(rows, true, false), [Reject as u8; 9]);
    }

    #[test]
    fn invalid_or_excess_facts_do_not_apply_a_prefix() {
        assert!(!delivered_batch(&mut [], false, true));
        assert!(delivered_batch(&mut [24; MAX_DELIVERIES], false, true));
        let mut excess = [24; MAX_DELIVERIES + 1];
        assert!(!delivered_batch(&mut excess, true, true));
        assert_eq!(excess, [24; MAX_DELIVERIES + 1]);
        let mut malformed = [24, 128];
        assert!(!delivered_batch(&mut malformed, false, true));
        assert_eq!(malformed, [24, 128]);
    }
}

/// Host-provided facts about one selected row. Timestamps are Unix
/// microseconds. A missing timestamp uses i64::MIN so epoch edits remain
/// distinguishable from messages that have never been changed.
#[derive(Clone, Copy, Debug)]
pub struct Revision {
    pub present: bool,
    pub outbound: bool,
    pub deleted: bool,
    pub canceled: bool,
    pub pending: bool,
    pub saved: bool,
    pub blank: bool,
    pub same_body: bool,
    pub bound: bool,
    pub previous_us: i64,
    pub candidate_us: i64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Edit {
    Empty,
    Unavailable,
    Canceled,
    Stale,
    Apply,
    Local { millis: i64, publish: bool },
}

const MAX_EDIT_MS: i64 = 8_640_000_000_000_000;
const EDIT_SKEW_MS: i64 = 300_000;

impl Revision {
    /// Advance the last observed revision. Only a locally corroborated
    /// stamp can survive a large clock correction. A legacy timestamp is
    /// useful within the skew window, even at sub-millisecond precision.
    pub fn local(self, stamp_ms: i64) -> Option<Edit> {
        if self.blank {
            return Some(Edit::Empty);
        }
        if !self.present || !self.outbound || self.deleted || !self.bound {
            return Some(Edit::Unavailable);
        }
        if self.canceled {
            return Some(Edit::Canceled);
        }
        if !(0..=MAX_EDIT_MS * 1000).contains(&self.candidate_us) {
            return None;
        }
        let now = self.candidate_us / 1000;
        let prior = self.previous_us / 1000;
        let owned = stamp_ms == prior && self.previous_us % 1000 == 0;
        let advance =
            self.previous_us >= 0 && prior < MAX_EDIT_MS && (owned || prior <= now + EDIT_SKEW_MS);
        Some(Edit::Local {
            millis: if advance { now.max(prior + 1) } else { now },
            publish: !self.pending && !self.saved,
        })
    }

    /// Encrypted controls may arrive repeatedly or out of order.
    pub fn incoming(self) -> Edit {
        if !self.present
            || self.outbound
            || self.deleted
            || !self.bound
            || self.blank
            || self.candidate_us <= self.previous_us
        {
            Edit::Stale
        } else {
            Edit::Apply
        }
    }

    /// A preview or queued edit authorizes exactly the selected revision.
    /// New transport evidence alone does not invalidate a forward.
    pub fn still_current(self, publish: bool) -> Edit {
        if !self.present
            || !self.bound
            || self.deleted
            || self.blank
            || !self.same_body
            || self.previous_us != self.candidate_us
            || (publish
                && (!self.outbound
                    || self.pending
                    || self.saved
                    || self.canceled
                    || self.candidate_us == i64::MIN))
        {
            Edit::Stale
        } else {
            Edit::Apply
        }
    }
}

/// A local toggle advances one actor and emoji clock. A remote control
/// carries an absolute state, so replays and earlier stamps are ignored.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Reaction {
    Ignore,
    Hold,
    Invalid,
    Unavailable,
    Apply { active: bool, advance: bool },
}

#[derive(Clone, Copy, Debug)]
pub struct ReactionInput {
    pub local: bool,
    pub present: bool,
    pub deleted: bool,
    pub blocked: bool,
    pub active: bool,
    pub bound: bool,
    pub units: usize,
    pub previous_us: i64,
    pub offered_us: i64,
}

impl ReactionInput {
    pub fn decide(self) -> Reaction {
        use Reaction::*;
        let max = MAX_EDIT_MS * 1000;
        if !(1..=32).contains(&self.units) || !(-max..=max).contains(&self.offered_us) {
            return Invalid;
        }
        if !self.bound || self.deleted || (self.local && (!self.present || self.blocked)) {
            return if self.local { Unavailable } else { Ignore };
        }
        if !self.present {
            return Hold;
        }
        let advance = self.offered_us <= self.previous_us;
        if self.local {
            if advance && self.previous_us >= max {
                return Unavailable;
            }
            return Apply {
                active: !self.active,
                advance,
            };
        }
        if advance {
            Ignore
        } else {
            Apply {
                active: self.active,
                advance: false,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reaction_clocks_advance_only_here_and_remote_updates_are_idempotent() {
        use Reaction::*;
        let row = ReactionInput {
            local: true,
            present: true,
            deleted: false,
            blocked: false,
            active: true,
            bound: true,
            units: 2,
            previous_us: 7,
            offered_us: 7,
        };
        assert_eq!(
            row.decide(),
            Apply {
                active: false,
                advance: true
            }
        );
        assert_eq!(
            ReactionInput {
                blocked: true,
                ..row
            }
            .decide(),
            Unavailable
        );
        assert_eq!(ReactionInput { units: 33, ..row }.decide(), Invalid);
        let remote = ReactionInput {
            local: false,
            ..row
        };
        assert_eq!(remote.decide(), Ignore);
        assert_eq!(
            ReactionInput {
                present: false,
                ..remote
            }
            .decide(),
            Hold
        );
        assert_eq!(
            ReactionInput {
                bound: false,
                present: false,
                ..remote
            }
            .decide(),
            Ignore
        );
        assert_eq!(
            ReactionInput {
                offered_us: 8,
                ..remote
            }
            .decide(),
            Apply {
                active: true,
                advance: false
            }
        );
    }

    #[test]
    fn only_a_corroborated_local_stamp_survives_clock_rollback() {
        let row = Revision {
            present: true,
            outbound: true,
            deleted: false,
            canceled: false,
            pending: false,
            saved: false,
            blank: false,
            same_body: true,
            bound: true,
            previous_us: 400_000_000,
            candidate_us: 123_000,
        };
        let local = |millis| {
            Some(Edit::Local {
                millis,
                publish: true,
            })
        };
        assert_eq!(row.local(-1), local(123));
        assert_eq!(row.local(400_000), local(400_001));
        assert_eq!(
            Revision {
                previous_us: 400_000_001,
                ..row
            }
            .local(400_000),
            local(123)
        );
        assert_eq!(
            Revision {
                previous_us: 123_678,
                ..row
            }
            .local(-1),
            local(124)
        );
        assert_eq!(
            Revision {
                previous_us: MAX_EDIT_MS * 1000,
                ..row
            }
            .local(MAX_EDIT_MS),
            local(123)
        );
        assert_eq!(
            Revision {
                deleted: true,
                ..row
            }
            .local(-1),
            Some(Edit::Unavailable)
        );
        assert_eq!(row.still_current(false), Edit::Stale);
        let same = Revision {
            candidate_us: row.previous_us,
            ..row
        };
        assert_eq!(same.still_current(true), Edit::Apply);
        assert_eq!(
            Revision {
                same_body: false,
                ..same
            }
            .still_current(false),
            Edit::Stale
        );
        let inbound = Revision {
            outbound: false,
            ..same
        };
        assert_eq!(inbound.incoming(), Edit::Stale);
        assert_eq!(
            Revision {
                candidate_us: row.previous_us + 1,
                ..inbound
            }
            .incoming(),
            Edit::Apply
        );
    }

    #[test]
    fn only_authorized_messages_can_confirm_routes_and_downloads() {
        use ReceiptAction::*;
        let direct = 2 | 8 | 16 | 32;
        let group = direct | 1;
        assert_eq!(admit_receipt(direct, PENDING), Record);
        assert_eq!(admit_receipt(direct ^ 8, PENDING), Reject);
        assert_eq!(admit_receipt(direct ^ 32, PENDING), Reject);
        assert_eq!(admit_receipt(2 | 8, UNCHANGED), Control);
        assert_eq!(admit_receipt(2, UNCHANGED), Reject);
        assert_eq!(admit_receipt(2 | 8 | 4, UNCHANGED), Reject);
        assert_eq!(admit_receipt(0, UNCHANGED), Reject);
        assert_eq!(admit_receipt(group, UNCHANGED), Reject);
        assert_eq!(admit_receipt(group ^ 8, PENDING), Reject);
        assert_eq!(admit_receipt(direct | 64, PENDING), Reject);
        assert_eq!(admit_receipt(direct | 64 | 4, PENDING), PriorOnly);
        assert_eq!(admit_receipt(group | 64 | 4, PENDING), PriorOnly);
        assert_eq!(admit_receipt(group | 64, PENDING), Record);
        assert_eq!(admit_receipt(direct | 64 | 4, DELIVERED), Record);
    }

    #[test]
    fn protected_states_late_receipts_and_unconfirmed_files() {
        assert_eq!(transition(READ, DELIVERED, 0), Some(UNCHANGED));
        assert_eq!(transition(DELIVERED, PENDING, GROUP), Some(UNCHANGED));
        assert_eq!(transition(PENDING, READ, THROUGH | OTHER), Some(UNCHANGED));
        assert_eq!(transition(RELAYED, READ, GROUP | FILE), Some(UNCHANGED));
        assert_eq!(transition(FAILED, READ, THROUGH), Some(UNCHANGED));
        assert_eq!(
            transition(LOCAL, DELIVERED, GROUP | FILE | COVERED),
            Some(READ)
        );
        assert_eq!(transition(DELIVERED, READ, THROUGH | OTHER), Some(READ));
        assert_eq!(transition(READ, UNCHANGED, GROUP), None);
        assert_eq!(transition(LOCAL, READ, THROUGH | GROUP), None);
        assert_eq!(aggregate(0), Some(DELIVERED));
        assert_eq!(aggregate(1 << CANCELED), Some(FAILED));
        assert_eq!(aggregate((1 << READ) | (1 << CANCELED)), Some(READ));
        assert_eq!(aggregate((1 << LOCAL) | (1 << RELAYED)), Some(RELAYED));
        assert_eq!(aggregate(1 << 7), None);
    }

    #[test]
    fn cached_history_delta_preserves_matrix_pending_and_rejects_bad_totals() {
        let facts = [PENDING, PENDING | OUTBOUND | PLAIN_MATRIX, LOCAL | OUTBOUND];
        let counts = delivery(&facts, 0, -1, -1).unwrap();
        assert_eq!(counts, (1 << 32) | 1);
        assert_eq!(delivery(&[], counts, 9, 11), Some(1 << 32));
        assert_eq!(delivery(&[], 0, 8, 8), None);
        assert_eq!(delivery(&[8], i64::from(i32::MAX), -1, -1), None);
        assert_eq!(delivery(&[7], 0, -1, -1), None);
        assert_eq!(delivery(&[0; DELIVERY_BATCH + 1], 0, -1, -1), None);
    }

    #[test]
    fn preview_extension_tracks_read_and_order_independently() {
        use PreviewStep::{Append, Compare};
        let step = |kind, key, next| advance_preview(kind, key, next, 10);
        let earlier = Some(Append {
            latest: false,
            unread: true,
        });
        let latest = Some(Append {
            latest: true,
            unread: false,
        });
        assert_eq!(step(1, 2, [1, 1, 11]), earlier);
        assert_eq!(step(1, 2, [1, 3, 10]), latest);
        assert_eq!(step(0, 0, [3, -4, NO_ARRIVAL]), latest);
        assert_eq!(
            step(0, 0, [0, 0, 11]),
            Some(Append {
                latest: false,
                unread: false
            })
        );
        assert_eq!(step(1, 1, [1, 1, 9]), Some(Compare));
        assert_eq!(step(3, 1, [2, 2, 9]), Some(Compare));
        assert_eq!(step(3, 1, [3, 1, 9]), Some(Compare));
        assert!(step(4, 1, [3, 1, 1]).is_none());
        assert!(step(1, 1, [4, 1, 1]).is_none());
    }

    #[test]
    fn preview_ties_unread_and_holes_carry_across_batches() {
        let start = [0; PREVIEW_FIELDS];
        let first = [[0, 0, 10], [1, -3, 5], [1, -3, 6]];
        let Preview::Summary(state) = preview(&first, 5, start).unwrap() else {
            panic!()
        };
        assert_eq!(state, [3, 2, -3, 1, 3, 7]);
        let next = [[1, -5, 11], [1, 1, NO_ARRIVAL]];
        assert_eq!(
            preview(&next, 5, state),
            Some(Preview::Summary([5, 5, 1, 2, 3, 5]))
        );
        assert_eq!(
            preview(&[[2, 1, 9]], 5, state),
            Some(Preview::FullComparison)
        );
        let ordered = [[3, 1, NO_ARRIVAL], [3, 2, -2]];
        assert_eq!(
            preview(&ordered, NO_ARRIVAL, start),
            Some(Preview::Summary([2, 2, 2, 1, 2, 12]))
        );
        assert_eq!(
            preview(&[[2, 3, 1], [2, 3, 2]], 0, start),
            Some(Preview::FullComparison)
        );
        assert!(preview(&[], 0, start).is_none());
        assert!(preview(&ordered, 0, [i64::MAX; 6]).is_none());
    }

    #[test]
    fn terms_are_conjunctive_and_fields_do_not_bleed_into_each_other() {
        // Terms AB, B. Messages AB, A, B, empty, AAB, BA.
        assert_eq!(
            search(
                &[1, 2, 2, 1, 2, 1, 2, 1, 1, 2, 2, 1],
                &[2, 3, 5, 6, 7, 7, 10, 12],
                2
            ),
            Some(0b010001)
        );
        assert_eq!(search(&[0xd83d, 0xd83d, 0xde00], &[1, 3], 1), Some(1));
    }

    #[test]
    fn repetitive_text_and_last_row() {
        let mut data = vec![1; MAX_TEXT + MAX_QUERY];
        data[MAX_QUERY - 1] = 2;
        data[MAX_TEXT + MAX_QUERY - 1] = 2;
        let mut ends = [MAX_QUERY as u32; MAX_ROWS + 1];
        ends[MAX_ROWS] = data.len() as u32;
        assert_eq!(search(&data, &ends, 1), Some(1 << 62));
        let ends = (1..=MAX_ROWS as u32 + 1).collect::<Vec<_>>();
        assert_eq!(search(&[7; MAX_ROWS + 1], &ends, 1), Some(i64::MAX as u64));
    }

    #[test]
    fn malformed_fields_and_excess_input_are_rejected() {
        assert_eq!(search(&[], &[], 0), None);
        assert_eq!(search(&[1], &[1], 1), None);
        assert_eq!(search(&[1], &[0, 1], 1), None);
        assert_eq!(search(&[1], &[1, 1, 1], 2), None);
        assert_eq!(search(&[1], &[1, 2, 1], 1), None);
        assert_eq!(search(&[1], &[1, 2], 1), None);
        assert_eq!(search(&[1], &[1; MAX_ROWS + 2], 1), None);
        let n = MAX_QUERY + 1;
        assert_eq!(search(&vec![1; n], &[n as u32; 2], 1), None);
        let n = MAX_TEXT + 2;
        assert_eq!(search(&vec![1; n], &[1, n as u32], 1), None);
    }
}

/// A pending direct text may leave over the linked Matrix room only for
/// the exact live pairing, login and body confirmed by the sender. Receipt
/// state received during the send always wins over a relayed status.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PlainMatrix {
    Refuse,
    Claim,
    Dispatch,
    Relayed,
    KeepReceipt,
    Release,
}

pub fn plain_matrix(stage: u8, state: u8, flags: u8) -> Option<PlainMatrix> {
    use PlainMatrix::*;
    if stage > 3 || state > FAILED || flags >= 64 {
        return None;
    }
    let owned = flags & 1 != 0;
    let text = flags & 2 != 0;
    let linked = flags & 4 != 0;
    let busy = flags & 8 != 0;
    let plain = flags & 16 != 0;
    let unchanged = flags & 32 != 0;
    let claimed = owned && busy && plain;
    let ready = owned && text && linked && unchanged && state == PENDING;
    Some(match stage {
        0 if ready && !busy && !plain => Claim,
        1 if ready && claimed => Dispatch,
        2 if claimed && text && unchanged && state == PENDING => Relayed,
        2 if claimed
            && text
            && unchanged
            && matches!(state, LOCAL | RELAYED | DELIVERED | READ) =>
        {
            KeepReceipt
        }
        3 if claimed && state == PENDING => Release,
        _ => Refuse,
    })
}

#[test]
fn plain_matrix_requires_an_exact_live_claim_and_cannot_recreate_a_message() {
    use PlainMatrix::*;
    assert_eq!(plain_matrix(0, PENDING, 39), Some(Claim));
    assert_eq!(plain_matrix(0, PENDING, 63), Some(Refuse));
    for bit in 0..6 {
        assert_eq!(plain_matrix(1, PENDING, 63 ^ (1 << bit)), Some(Refuse));
    }
    assert_eq!(plain_matrix(1, PENDING, 63), Some(Dispatch));
    assert_eq!(plain_matrix(1, READ, 63), Some(Refuse));
    assert_eq!(plain_matrix(2, PENDING, 63), Some(Relayed));
    assert_eq!(plain_matrix(2, PENDING, 62), Some(Refuse));
    assert_eq!(plain_matrix(2, READ, 63), Some(KeepReceipt));
    assert_eq!(plain_matrix(2, CANCELED, 63), Some(Refuse));
    assert_eq!(plain_matrix(3, PENDING, 25), Some(Release));
    assert_eq!(plain_matrix(3, PENDING, 24), Some(Refuse));
    assert_eq!(plain_matrix(4, PENDING, 25), None);
}

/// A recurring period belongs to the local calendar day it starts on.
/// Subtracting a duration from a wall clock can choose the wrong weekday
/// around a daylight-saving transition.
pub fn quiet_hours(days: u8, weekday: u8, minute: u16, start: u16, end: u16) -> Option<bool> {
    if days > 127 || !(1..=7).contains(&weekday) || minute >= 1440 || start >= 1440 || end >= 1440 {
        return None;
    }
    let today = days & (1 << (weekday - 1)) != 0;
    let previous = days & (1 << ((weekday + 5) % 7)) != 0;
    Some(if start <= end {
        today && minute >= start && minute < end
    } else {
        (today && minute >= start) || (previous && minute < end)
    })
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Notification {
    Skip,
    Generic,
    Sender,
    Full,
}

/// The UI renders localized labels only after deciding whether sender
/// and content may be shown. Mentions-only applies to group chats.
pub fn notification(flags: u8, preview: u8) -> Option<Notification> {
    if flags >= 64 || preview > 2 {
        return None;
    }
    let enabled = flags & 1 != 0;
    let muted = flags & 2 != 0;
    let focused = flags & 4 != 0;
    let group = flags & 8 != 0;
    let mentions = flags & 16 != 0;
    let mentioned = flags & 32 != 0;
    Some(
        if !enabled || muted || focused || (group && mentions && !mentioned) {
            Notification::Skip
        } else {
            match preview {
                0 => Notification::Full,
                1 => Notification::Sender,
                _ => Notification::Generic,
            }
        },
    )
}

/// First five words retain count, newest inbound ordinal and timestamp,
/// order family and tail length. The remaining five key/ordinal pairs are
/// the visible inbound tail. Ordinals are one based, zero means absent.
pub const NOTICE_STATE: usize = 15;
pub const NOTICE_BATCH: usize = 512;

pub fn notification_tail(rows: &[[i64; 3]], summary: &mut [i64; NOTICE_STATE]) -> Option<bool> {
    notice_window(rows, summary).map(|result| result == NoticeWindow::Exact)
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum NoticeWindow {
    Mixed,
    Exact,
    Tied,
}

/// Keep the five greatest distinct visible inbound keys. An ordinal of
/// zero marks a tied key. Its relative order requires the full comparator,
/// but five greater keys make the whole tie irrelevant to the preview.
/// A mixed journal always requires the deployed order, even after appends.
pub fn notice_window(rows: &[[i64; 3]], summary: &mut [i64; NOTICE_STATE]) -> Option<NoticeWindow> {
    let (meta, tail) = summary.split_at_mut(5);
    if rows.len() > NOTICE_BATCH
        || !(0..=i32::MAX as i64 - rows.len() as i64).contains(&meta[0])
        || !(0..=meta[0]).contains(&meta[1])
        || !(0..=2).contains(&meta[3])
        || !(0..=5).contains(&meta[4])
        || meta[4] > meta[0]
        || (meta[4] != 0 && (meta[1] == 0 || meta[3] == 0))
    {
        return None;
    }
    for i in 0..meta[4] as usize {
        if !(0..=meta[0]).contains(&tail[2 * i + 1]) || (i > 0 && tail[2 * i] <= tail[2 * i - 2]) {
            return None;
        }
    }
    for &[stamp, key, flags] in rows {
        if !(0..=7).contains(&flags) {
            return None;
        }
        meta[0] += 1;
        let incoming = flags & 1 == 0;
        if incoming && (meta[1] == 0 || stamp > meta[2]) {
            meta[1] = meta[0];
            meta[2] = stamp;
        }
        if flags & 2 == 0 {
            continue;
        }
        let order = if flags & 4 != 0 { 2 } else { 1 };
        if meta[3] != 0 && meta[3] != order {
            return Some(NoticeWindow::Mixed);
        }
        meta[3] = order;
        if !incoming {
            continue;
        }
        let mut count = meta[4] as usize;
        if count == 5 && key < tail[0] {
            continue;
        }
        if let Some(i) = (0..count).find(|i| tail[2 * i] == key) {
            tail[2 * i + 1] = 0;
            continue;
        }
        if count == 5 {
            tail.copy_within(2.., 0);
            count -= 1;
        }
        let at = (0..count).find(|i| tail[i * 2] > key).unwrap_or(count);
        tail.copy_within(at * 2..count * 2, at * 2 + 2);
        tail[2 * at] = key;
        tail[2 * at + 1] = meta[0];
        meta[4] = (count + 1) as i64;
    }
    Some(if (0..meta[4] as usize).any(|i| tail[2 * i + 1] == 0) {
        NoticeWindow::Tied
    } else {
        NoticeWindow::Exact
    })
}

#[cfg(test)]
mod notice_tests {
    use super::*;
    #[test]
    fn overnight_periods_belong_to_the_starting_day() {
        assert_eq!(quiet_hours(64, 1, 359, 1320, 360), Some(true));
        assert_eq!(quiet_hours(64, 1, 360, 1320, 360), Some(false));
        assert_eq!(quiet_hours(1, 1, 359, 1320, 360), Some(false));
        assert_eq!(quiet_hours(1, 1, 1320, 1320, 360), Some(true));
        assert_eq!(quiet_hours(1, 1, 1320, 1320, 1320), Some(false));
        assert_eq!(quiet_hours(255, 1, 0, 0, 0), None);
    }
    #[test]
    fn full_preview_never_overrides_focus_mute_or_mentions() {
        use Notification::*;
        for flags in [0, 3, 5, 25] {
            assert_eq!(notification(flags, 0), Some(Skip));
        }
        assert_eq!(notification(57, 0), Some(Full));
        assert_eq!(notification(17, 1), Some(Sender));
        assert_eq!(notification(1, 2), Some(Generic));
        assert_eq!(notification(1, 3), None);
    }
    #[test]
    fn latest_by_clock_is_independent_of_visible_journal_tail() {
        let mut state = [0; NOTICE_STATE];
        assert_eq!(
            notification_tail(&[[1, 8, 6], [9, 1, 6], [2, 2, 6], [3, 4, 6]], &mut state),
            Some(true)
        );
        assert_eq!(
            notification_tail(&[[4, 6, 6], [5, 7, 6], [10, 9, 7], [6, 5, 6]], &mut state),
            Some(true)
        );
        assert_eq!(state, [8, 2, 9, 2, 5, 4, 4, 5, 8, 6, 5, 7, 6, 8, 1]);
        assert_eq!(notification_tail(&[[1, 7, 6]], &mut state), Some(false));
        assert_eq!(notification_tail(&[[1, 20, 2]], &mut state), Some(false));
    }

    #[test]
    fn retired_ties_allow_incremental_selection_again() {
        use NoticeWindow::*;
        let mut state = [0; NOTICE_STATE];
        let tied = [[10, 0, 6], [18, 0, 6], [19, 0, 6], [19, 0, 6]];
        assert_eq!(notice_window(&tied, &mut state), Some(Tied));
        assert_eq!(&state[..7], &[4, 3, 19, 2, 1, 0, 0]);
        let tail = [[9, 4, 6], [8, 2, 6], [2, 1, 6], [7, 3, 6], [4, 9, 7]];
        assert_eq!(notice_window(&tail, &mut state), Some(Tied));
        let mut branch = state;
        assert_eq!(notice_window(&[[20, 9, 3]], &mut branch), Some(Mixed));
        assert_eq!(notice_window(&[[7, 5, 6]], &mut state), Some(Exact));
        assert_eq!(state, [10, 3, 19, 2, 5, 1, 7, 2, 6, 3, 8, 4, 5, 5, 10]);
        assert_eq!(notice_window(&[[23, 0, 6]], &mut state), Some(Exact));
        assert_eq!(&state[..3], &[11, 11, 23]);
        assert_eq!(notice_window(&[[5, 1, 6]], &mut state), Some(Tied));
    }

    #[test]
    fn notification_continuations_validate_retained_ordinals_and_keys() {
        let mut state = [0; NOTICE_STATE];
        let rows = [[0, 0, 2], [1, 1, 2]];
        assert_eq!(notice_window(&rows, &mut state), Some(NoticeWindow::Exact));
        for (i, broken) in [(0, 1), (1, 0), (3, 0), (4, 6), (6, -1), (7, 0), (8, 3)] {
            let mut bad = state;
            bad[i] = broken;
            assert_eq!(notice_window(&rows, &mut bad), None);
        }
    }
}

/// Choose how a decrypted, authorized live copy participates in group
/// history. Signed rows always win over a claim from a live envelope.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum GroupProjection {
    Reject,
    Acknowledge,
    AttachOrder,
    Append,
    AppendOrdered,
}

#[derive(Clone, Copy, Debug)]
pub struct GroupCopy {
    pub version: i64,
    pub current_version: i64,
    pub verified_lamport: i64,
    pub claim: Option<i64>,
    pub known: bool,
    pub has_order: bool,
    pub conflict: bool,
    pub deleted: bool,
}

impl GroupCopy {
    pub fn projection(self) -> GroupProjection {
        use GroupProjection::*;
        if self.version < 0
            || self.version > self.current_version
            || self.verified_lamport < 0
            || self.conflict
            || self.deleted
            || (!self.known && self.has_order)
        {
            return Reject;
        }
        // Each live claim is compared to the last verified position.
        // Stacking unverified claims must not advance the bound.
        let ordered = self
            .claim
            .is_some_and(|mark| (0..=self.verified_lamport.saturating_add(1024)).contains(&mark));
        match (self.known, ordered && !self.has_order) {
            (true, false) => Acknowledge,
            (true, true) => AttachOrder,
            (false, false) => Append,
            (false, true) => AppendOrdered,
        }
    }
}

#[cfg(test)]
mod group_copy_tests {
    use super::{GroupCopy, GroupProjection::*};

    fn live() -> GroupCopy {
        GroupCopy {
            version: 1,
            current_version: 2,
            verified_lamport: 42,
            claim: Some(1066),
            known: false,
            has_order: false,
            conflict: false,
            deleted: false,
        }
    }

    #[test]
    fn old_membership_and_bounded_claims_preserve_signed_order() {
        let mut row = live();
        assert_eq!(row.projection(), AppendOrdered);
        row.claim = Some(1067);
        assert_eq!(row.projection(), Append);
        row.known = true;
        assert_eq!(row.projection(), Acknowledge);
        row.claim = Some(3);
        assert_eq!(row.projection(), AttachOrder);
        row.has_order = true;
        assert_eq!(row.projection(), Acknowledge);
        row.has_order = false;
        row.verified_lamport = i64::MAX - 3;
        row.claim = Some(i64::MAX);
        assert_eq!(row.projection(), AttachOrder);
    }

    #[test]
    fn conflicts_tombstones_and_future_membership_never_publish() {
        for row in [
            GroupCopy {
                deleted: true,
                ..live()
            },
            GroupCopy {
                conflict: true,
                ..live()
            },
            GroupCopy {
                version: 3,
                ..live()
            },
            GroupCopy {
                version: -1,
                ..live()
            },
            GroupCopy {
                has_order: true,
                ..live()
            },
        ] {
            assert_eq!(row.projection(), Reject);
        }
    }
}

/// Text publication, handoff after persistence, failed handoff and
/// cancellation all use current facts supplied by the profile owner.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Compose {
    Ignore,
    Reject,
    Save,
    Hold,
    Send,
    Retry,
    Cancel,
    CancelFile,
    NotPending,
}

pub fn compose(stage: u8, flags: u16) -> Option<Compose> {
    use Compose::*;
    if stage > 3 || flags > 511 {
        return None;
    }
    let bound = flags & 3 == 3;
    let saved = flags & 4 != 0;
    let eligible = flags & 8 != 0;
    let accepted = flags & 16 != 0;
    let explicit = flags & 32 != 0;
    let current = flags & 64 != 0;
    let pending = flags & 128 != 0;
    let file = flags & 256 != 0;
    Some(match stage {
        0 if !bound || file => Reject,
        0 if saved => Save,
        0 if !eligible || (explicit && !accepted) => Reject,
        0 if !accepted => Hold,
        0 => Send,
        3 if !bound || !current => Reject,
        3 if !pending => NotPending,
        3 if file && eligible && accepted && !saved => CancelFile,
        3 => Cancel,
        _ if !bound || !current || saved || file || !eligible || !accepted || !pending => Ignore,
        1 => Send,
        _ => Retry,
    })
}

#[test]
fn direct_composition_rechecks_acceptance_and_protects_later_receipts() {
    use Compose::*;
    assert_eq!(compose(0, 7), Some(Save));
    assert_eq!(compose(0, 6), Some(Reject));
    assert_eq!(compose(0, 11), Some(Hold));
    assert_eq!(compose(0, 43), Some(Reject));
    assert_eq!(compose(0, 59), Some(Send));
    let live = 3 | 8 | 16 | 64 | 128;
    assert_eq!(compose(1, live), Some(Send));
    assert_eq!(compose(2, live), Some(Retry));
    for lost in [1, 2, 8, 16, 64, 128] {
        assert_eq!(compose(1, live ^ lost), Some(Ignore));
        assert_eq!(compose(2, live ^ lost), Some(Ignore));
    }
    assert_eq!(compose(3, live ^ 128), Some(NotPending));
    assert_eq!(compose(3, live | 256), Some(CancelFile));
    assert_eq!(compose(3, (live | 256) ^ 16), Some(Cancel));
    assert_eq!(compose(3, live ^ 64), Some(Reject));
    assert_eq!(compose(4, live), None);
    assert_eq!(compose(0, 512), None);
}

/// A platform event may arrive before the first unlock, during a replay,
/// or while a reply is waiting on transport. The caller retains the text.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum NoticeAction {
    Ignore,
    Queue,
    Mark,
    Reply,
    Answer,
    Decline,
    FailedHidden,
    FailedSender,
    FailedFull,
}

pub fn notice_action(kind: u8, bits: u16, queued: u8, preview: u8) -> Option<NoticeAction> {
    use NoticeAction::*;
    if bits > 1023 || kind > 4 || preview > 2 {
        return None;
    }
    let current = bits & 1 != 0;
    let opening = bits & 2 != 0;
    let replay = bits & 4 != 0;
    let target = bits & 8 != 0;
    let visible = bits & 16 != 0;
    let typed = bits & 32 != 0;
    let ringing = bits & 64 != 0;
    let failed = bits & 128 != 0;
    let sent = bits & 256 != 0;
    let bounded = bits & 512 != 0;
    Some(match kind {
        0 => Ignore,
        _ if opening && !replay && !sent && !failed && queued < 32 => Queue,
        _ if !current || opening => Ignore,
        2 if typed && !sent && (failed || !target || bounded && !visible) => match preview {
            0 => FailedFull,
            1 => FailedSender,
            _ => FailedHidden,
        },
        _ if failed => Ignore,
        1 if target && visible => Mark,
        2 if typed && !sent => Reply,
        2 if sent && target && visible => Mark,
        3 if ringing => Answer,
        4 if ringing => Decline,
        _ => Ignore,
    })
}

#[test]
fn notice_replay_and_privacy_remain_bound_to_the_initial_owner() {
    use NoticeAction::*;
    let reply = 1 | 8 | 16 | 32 | 512;
    assert_eq!(notice_action(2, 2 | 32, 31, 0), Some(Queue));
    assert_eq!(notice_action(2, 2 | 32, 32, 0), Some(Ignore));
    assert_eq!(notice_action(2, 2 | 4 | 32, 0, 0), Some(Ignore));
    assert_eq!(notice_action(2, reply, 0, 2), Some(Reply));
    assert_eq!(notice_action(2, reply ^ 16, 0, 2), Some(FailedHidden));
    assert_eq!(notice_action(2, reply | 128, 0, 1), Some(FailedSender));
    assert_eq!(notice_action(2, reply | 256, 0, 0), Some(Mark));
    assert_eq!(notice_action(2, reply | 256 | 128, 0, 0), Some(Ignore));
    for bits in [reply, reply | 256, reply | 128] {
        assert_eq!(notice_action(2, bits ^ 1, 0, 0), Some(Ignore));
    }
    assert_eq!(notice_action(3, 65, 0, 0), Some(Answer));
    assert_eq!(notice_action(4, 65, 0, 0), Some(Decline));
    assert_eq!(notice_action(4, 1, 0, 0), Some(Ignore));
    assert_eq!(notice_action(1, 1024, 0, 0), None);
}

/// Sender previews may describe a redirected page. Receiver previews
/// must identify the first web link of this message exactly.
pub fn attached_preview(flags: u8, image_bytes: i64) -> Option<u8> {
    if flags > 63 || image_bytes < -1 {
        return None;
    }
    let current = flags & 1 != 0;
    let enabled = flags & 2 != 0;
    let sending = flags & 4 != 0;
    let attach = flags & 8 != 0;
    let link = flags & 16 != 0;
    let same = flags & 32 != 0;
    Some(
        if !current || !enabled || !link || if sending { !attach } else { !same } {
            0
        } else if image_bytes >= 0 && (sending || image_bytes <= 16 * 1024) {
            2
        } else {
            1
        },
    )
}

/// Per-URL single-flight admission. A new request may not bypass an
/// existing queued one or leave unbounded waiters on a busy connection.
pub fn preview_request(flags: u8, age: i64, failed_age: i64, outstanding: u32) -> Option<u8> {
    if flags > 15 {
        return None;
    }
    let active = flags & 1 != 0;
    let cached = flags & 2 != 0;
    let failed = flags & 4 != 0;
    let loading = flags & 8 != 0;
    Some(if !active {
        0
    } else if cached && age <= 604_800_000_000 {
        1
    } else if failed && (0..3_600_000_000).contains(&failed_age) {
        0
    } else if loading {
        2
    } else if outstanding >= 200 {
        0
    } else {
        3
    })
}

#[test]
fn preview_routes_and_receivers_enforce_independent_limits() {
    assert_eq!(attached_preview(31, 20_000), Some(2));
    assert_eq!(attached_preview(23, 1), Some(0));
    assert_eq!(attached_preview(19, 100), Some(0));
    assert_eq!(attached_preview(51, 16_384), Some(2));
    assert_eq!(attached_preview(51, 16_385), Some(1));
    assert_eq!(attached_preview(50, 1), Some(0));
    assert_eq!(attached_preview(51, -2), None);
    assert_eq!(preview_request(15, 100, 100, 500), Some(1));
    assert_eq!(preview_request(5, 0, 3_600_000_000, 0), Some(3));
    assert_eq!(preview_request(9, 0, 0, 200), Some(2));
    assert_eq!(preview_request(1, 0, 0, 200), Some(0));
    assert_eq!(preview_request(3, 604_800_000_001, 0, 5), Some(3));
    assert_eq!(preview_request(14, 0, 0, 0), Some(0));
}

/// A read may confirm earlier delivered rows. A targeted update may
/// share immutable pages only when a complete ordinal index fits. Keep
/// full scans for caller-owned lists and sparse legacy duplicates.
pub fn receipt_scope(length: i64, flags: u8) -> Option<u8> {
    if length < 0 || flags > 7 || flags & 6 == 4 {
        return None;
    }
    let immutable = flags & 1 != 0;
    let through = flags & 2 != 0;
    let target_only = flags & 4 != 0;
    if through && !target_only {
        return Some(2);
    }
    Some(u8::from(immutable && (64..=131_072).contains(&length)))
}

#[test]
fn receipt_scope_does_not_narrow_a_read_boundary() {
    assert_eq!(receipt_scope(64, 1), Some(1));
    assert_eq!(receipt_scope(131_072, 7), Some(1));
    assert_eq!(receipt_scope(64, 3), Some(2));
    assert_eq!(receipt_scope(64, 2), Some(2));
    assert_eq!(receipt_scope(64, 6), Some(0));
    assert_eq!(receipt_scope(63, 1), Some(0));
    assert_eq!(receipt_scope(131_073, 1), Some(0));
    assert_eq!(receipt_scope(64, 4), None);
    assert_eq!(receipt_scope(-1, 0), None);
}

/// Merge evidence for one (recipient, route) only. Advancing a milestone
/// replaces its evidence once. A later byte counter may grow separately
/// without changing timestamp, authenticated sender or observed clock.
pub fn route_trace(mark: u8, observed: u8, bytes: i64, received: i64) -> Option<u8> {
    if mark > 3 || observed > 3 {
        return None;
    }
    let prior = bytes.max(0);
    Some(if observed > mark {
        if received > prior {
            3 // higher milestone, new byte maximum
        } else if prior > 0 {
            2 // higher milestone with a prior byte maximum
        } else {
            1 // higher milestone, no positive counter
        }
    } else if received > bytes {
        4 // higher counter only
    } else {
        0
    })
}

#[test]
fn route_evidence_advances_without_replacing_a_confirmed_receipt() {
    assert_eq!(route_trace(0, 3, 0, 0), Some(1));
    assert_eq!(route_trace(1, 2, 10, 4), Some(2));
    assert_eq!(route_trace(2, 3, 10, i64::MAX), Some(3));
    assert_eq!(route_trace(3, 0, 10, 12), Some(4));
    assert_eq!(route_trace(3, 3, 10, 10), Some(0));
    assert_eq!(route_trace(1, 1, -5, -2), Some(4));
    assert_eq!(route_trace(4, 3, 4, 0), None);
}

/// Ingress overlaps can be reauthenticated after the first handler returns.
/// A rejected copy remains eligible for transport redelivery. These bounds
/// account for detached batches until their replay actually finishes.
pub fn overlap_cost(flags: u8, batches: u32, copies: u32, held: u32, units: u32) -> Option<u32> {
    const LIMIT: u32 = 4 * 1024 * 1024;
    if flags != 3 || copies >= 8 || batches > 256 || (copies == 0 && batches == 256) {
        return None;
    }
    // A conservative two bytes per UTF-16 code unit plus a record charge.
    let bytes = units.checked_mul(2)?.checked_add(256)?;
    (held.checked_add(bytes)? <= LIMIT).then_some(bytes)
}

#[test]
fn duplicate_copies_require_a_matching_envelope_and_a_replay_slot() {
    const LIMIT: u32 = 4 * 1024 * 1024;
    assert_eq!(overlap_cost(3, 0, 0, 0, 50), Some(356));
    assert_eq!(overlap_cost(1, 0, 0, 0, 50), None);
    assert_eq!(overlap_cost(2, 0, 0, 0, 50), None);
    assert_eq!(overlap_cost(3, 256, 0, 0, 50), None);
    assert_eq!(overlap_cost(3, 256, 7, 0, 50), Some(356));
    assert_eq!(overlap_cost(3, 200, 8, 0, 50), None);
    assert_eq!(overlap_cost(3, 1, 1, LIMIT - 356, 50), Some(356));
    assert_eq!(overlap_cost(3, 1, 1, LIMIT - 355, 50), None);
    assert_eq!(overlap_cost(3, 1, 1, 0, u32::MAX), None);
}

/// Return a stable permutation (one nibble per source position), followed
/// by counts of contact exchanges and bundles. Only these two setup kinds
/// go ahead of the whole batch. Session traffic, including bulk keys, must
/// stay inside its arrival run to respect the skipped-message window.
pub fn ingress_run(tags: u64, len: u8) -> Option<i64> {
    if !(1..=12).contains(&len) || tags >> (len * 5) != 0 {
        return None;
    }
    let mut buckets = [0u16; 6];
    for slot in 0..len {
        let rank = match (tags >> (slot * 5)) & 31 {
            1 => 0,       // contact exchange
            2 => 1,       // bundle
            3..=8 => 2,   // bulk key, routes, lobby, group, contact removal
            12..=21 => 3, // acknowledgements and probes
            0 => 4,       // messages, including unknown future kinds
            9..=11 => 5,  // edits, deletions and reactions
            _ => return None,
        };
        buckets[rank] |= 1 << slot;
    }
    let mut plan =
        (i64::from(buckets[0].count_ones()) << 48) | (i64::from(buckets[1].count_ones()) << 52);
    let mut shift = 0;
    for mut bucket in buckets {
        while bucket != 0 {
            plan |= i64::from(bucket.trailing_zeros()) << shift;
            bucket &= bucket - 1;
            shift += 4;
        }
    }
    Some(plan)
}

#[test]
fn ingress_keeps_tied_arrivals_and_moves_only_setup_ahead_of_the_batch() {
    fn run(tags: &[u64]) -> Option<i64> {
        let bits = tags.iter().rev().fold(0, |acc, &tag| acc << 5 | tag);
        ingress_run(bits, tags.len() as u8)
    }
    assert_eq!(run(&[]), None);
    assert_eq!(run(&[0; 13]), None);
    assert_eq!(run(&[22]), None);
    assert_eq!(ingress_run(32, 1), None);
    assert_eq!(run(&[0; 12]), Some(0xba98_7654_3210));
    assert_eq!(run(&[1; 12]), Some(0x0c_ba98_7654_3210));
    assert_eq!(run(&[2; 12]), Some(0xc0_ba98_7654_3210));
    // 3,6 contact; 1,9 bundle; 4,8 early; 2,10 ack; 0,7 messages; 5,11 late
    assert_eq!(
        run(&[0, 2, 12, 1, 8, 11, 1, 0, 3, 2, 21, 9]),
        Some(0x22_b570_a284_9163)
    );
}

/// Select validation for one inbound envelope. This is a shape check only.
/// No route, identity or message becomes trusted by passing this check.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Inbound {
    Drop,
    Lobby,
    Link,
    Exchange,
    Pair,
    Session,
}

pub fn inbound(protocol: i64, age_micros: i64, flags: u32) -> Inbound {
    use Inbound::*;
    const DAY: i64 = 86_400_000_000;
    const LOBBY: u32 = 1;
    const LINK: u32 = 2;
    const EXCHANGE: u32 = 4;
    const ADDRESSED: u32 = 8;
    const LINK_OPEN: u32 = 16;
    const PAIR_KIND: u32 = 32;
    const SESSION_KIND: u32 = 64;
    const SESSION_READY: u32 = 128;
    const SESSION_TYPE: u32 = 256;
    const PAYLOAD: u32 = 512;
    const NONCE: u32 = 1024;
    const ENCRYPTED: u32 = 2048;
    const MAC: u32 = 4096;
    if flags >= 8192 || !(-DAY..=30 * DAY).contains(&age_micros) {
        return Drop;
    }
    let kind = flags & (LOBBY | LINK | EXCHANGE);
    if kind == LOBBY {
        // The reserved mailbox has a separate owner and LAN policy.
        return if protocol == 1 { Lobby } else { Drop };
    }
    if kind.count_ones() > 1 || flags & ADDRESSED == 0 {
        return Drop;
    }
    let fields = flags & (PAYLOAD | NONCE | ENCRYPTED | MAC);
    let session = SESSION_KIND | SESSION_READY | SESSION_TYPE;
    match protocol {
        1 if kind == LINK && flags & LINK_OPEN != 0 && fields & PAYLOAD != 0 => Link,
        1 if kind == EXCHANGE && fields & PAYLOAD != 0 => Exchange,
        2 if flags & PAIR_KIND != 0 && fields == NONCE | ENCRYPTED | MAC => Pair,
        3 if flags & session == session && fields == ENCRYPTED => Session,
        _ => Drop,
    }
}

#[test]
fn envelope_shape_requires_addressing_live_handlers_and_complete_fields() {
    use Inbound::*;
    const DAY: i64 = 86_400_000_000;
    assert_eq!(inbound(1, 0, 1), Lobby);
    assert_eq!(inbound(2, 0, 1), Drop);
    assert_eq!(inbound(1, 0, 2 | 8 | 16 | 512), Link);
    assert_eq!(inbound(1, 0, 2 | 8 | 512), Drop);
    assert_eq!(inbound(1, 0, 4 | 8 | 512), Exchange);
    let pair = 8 | 32 | 1024 | 2048 | 4096;
    let session = 8 | 64 | 128 | 256 | 2048;
    assert_eq!(inbound(2, -DAY, pair), Pair);
    assert_eq!(inbound(2, -DAY - 1, pair), Drop);
    assert_eq!(inbound(3, 30 * DAY, session), Session);
    assert_eq!(inbound(3, 30 * DAY + 1, session), Drop);
    for bit in [8, 32, 512, 1024, 2048, 4096, 8192] {
        assert_eq!(inbound(2, 0, pair ^ bit), Drop);
    }
    for bit in [8, 64, 128, 256, 512, 1024, 2048, 4096, 8192] {
        assert_eq!(inbound(3, 0, session ^ bit), Drop);
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum CallPlan {
    Ignore,
    Send,
    Disabled,
    NoMedia,
    Refresh,
    Busy,
    Receive,
    Answer,
    Finish,
    Acknowledge,
}

/// Signal admission, before publication and again at outbound handoff.
/// Terminal controls and busy replies can outlive the local call. A queued
/// invitation must still belong to the same outgoing ringing session.
pub fn call_plan(action: u8, flags: u16, age_micros: i64) -> CallPlan {
    use CallPlan::*;
    const OUTBOUND: u16 = 1;
    const AUTHORIZED: u16 = 2;
    const ACTIVE: u16 = 4;
    const ENABLED: u16 = 8;
    const MEDIA: u16 = 16;
    const CAPABLE: u16 = 32;
    const FOREGROUND_ALLOWED: u16 = 64;
    const ORIGINATOR: u16 = 128;
    const RINGING: u16 = 256;
    if flags >= 512 || flags & AUTHORIZED == 0 || !(1..=8).contains(&action) {
        return Ignore;
    }
    let outbound = flags & OUTBOUND != 0;
    let active = flags & ACTIVE != 0;
    let originator = flags & ORIGINATOR != 0;
    if action == 1 {
        if outbound && !(active && originator && flags & RINGING != 0) {
            return Ignore;
        }
        if flags & ENABLED == 0 {
            return Disabled;
        }
        if flags & MEDIA == 0 {
            return NoMedia;
        }
        if flags & CAPABLE == 0 {
            return Refresh;
        }
        if outbound {
            return if (-5_000_000..=45_000_000).contains(&age_micros) {
                Send
            } else {
                Ignore
            };
        }
        if flags & FOREGROUND_ALLOWED == 0 {
            return Busy;
        }
        if !(-5_000_000..=45_000_000).contains(&age_micros) {
            return Acknowledge;
        }
        return Receive;
    }
    let terminal = (3..=6).contains(&action);
    if outbound {
        return if terminal || (active && (action != 2 || !originator)) {
            Send
        } else {
            Ignore
        };
    }
    match (active, action) {
        (false, _) => Ignore,
        (true, 2) => Answer,
        (true, 3..=6) => Finish,
        _ => Acknowledge,
    }
}

#[test]
fn calls_keep_remote_acceptance_local_ringing_and_terminal_sends_distinct() {
    use CallPlan::*;
    assert_eq!(call_plan(1, 510, 45_000_000), Receive);
    assert_eq!(call_plan(1, 510, 45_000_001), Acknowledge);
    assert_eq!(call_plan(1, 510, -5_000_001), Acknowledge);
    assert_eq!(call_plan(1, 510 ^ 64, 0), Busy);
    assert_eq!(call_plan(1, 510 ^ 32, 0), Refresh);
    assert_eq!(call_plan(1, 510 ^ 16, 0), NoMedia);
    assert_eq!(call_plan(1, 510 ^ 8, 0), Disabled);
    for bit in [2, 4, 128, 256] {
        assert_eq!(call_plan(1, 511 ^ bit, 0), Ignore);
    }
    assert_eq!(call_plan(1, 511, 0), Send);
    assert_eq!(call_plan(2, 6, 0), Answer);
    assert_eq!(call_plan(2, 7, 0), Send);
    assert_eq!(call_plan(2, 7 | 128, 0), Ignore);
    for action in 3..=6 {
        assert_eq!(call_plan(action, 3, 0), Send);
        assert_eq!(call_plan(action, 2, 0), Ignore);
        assert_eq!(call_plan(action, 6, 0), Finish);
    }
    assert_eq!(call_plan(7, 3, 0), Ignore);
    assert_eq!(call_plan(8, 6, 0), Acknowledge);
    assert_eq!(call_plan(9, 511, 0), Ignore);
}

/// Finish an inbound batch. Only the last overlapping handler flushes the
/// UI. Parking a transfer still requires a write, since the relay caller
/// skips its ordinary pre-acknowledgment write for telemetry-only batches.
pub fn batch_actions(flags: u16) -> Option<u8> {
    const LIVE: u16 = 1;
    const LAST: u16 = 2;
    const DIRTY: u16 = 4;
    const REVISION: u16 = 8;
    const PARKED: u16 = 16;
    const DURABLE: u16 = 32;
    const CALLER_SAVES: u16 = 64;
    const STRICT: u16 = 128;
    const FAILED: u16 = 256;
    if flags >= 512 {
        return None;
    }
    if flags & LIVE == 0 {
        return Some(16); // Retain the lease, never write the replacement profile.
    }
    let publish = flags & (LAST | DIRTY) == LAST | DIRTY;
    let refresh = publish && flags & REVISION != 0;
    let save = flags & PARKED != 0 && flags & (DURABLE | CALLER_SAVES) != DURABLE | CALLER_SAVES;
    let fail = flags & (STRICT | FAILED) == STRICT | FAILED;
    Some(
        u8::from(publish)
            | (u8::from(refresh) << 1)
            | (u8::from(save) << 2)
            | (u8::from(fail) << 3),
    )
}

#[test]
fn batches_preserve_parked_writes_and_release_only_current_notifications() {
    assert_eq!(batch_actions(0), Some(16));
    assert_eq!(batch_actions(510), Some(16));
    assert_eq!(batch_actions(1 | 4 | 8), Some(0));
    assert_eq!(batch_actions(1 | 2 | 4), Some(1));
    assert_eq!(batch_actions(1 | 2 | 4 | 8), Some(3));
    assert_eq!(batch_actions(1 | 16 | 64), Some(4));
    assert_eq!(batch_actions(1 | 16 | 32), Some(4));
    assert_eq!(batch_actions(1 | 16 | 32 | 64), Some(0));
    assert_eq!(batch_actions(1 | 16 | 128 | 256), Some(12));
    assert_eq!(batch_actions(512), None);
}

/// Deferred writes share the first timer. An ordinary explicit save takes
/// the pending callers with it, but a vetoable contact decision never does.
/// Completion tickets describe writes, never captured snapshots. A later
/// lifecycle retry serializes the current profile.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SaveAction {
    Retired,
    Join,
    Schedule,
    Write,
    Drain,
    Wait,
    Publish,
    Retry,
}

pub fn save_action(
    event: u8,
    flags: u8,
    ticket: u64,
    published: u64,
    failed: u64,
) -> Option<SaveAction> {
    use SaveAction::*;
    const LIVE: u8 = 1;
    const PENDING: u8 = 2;
    const EXTERNAL_CHANGES: u8 = 4;
    const SUCCESS: u8 = 8;
    const CLAIMED: u8 = 16;
    const STAGED: u8 = 32;
    if flags >= 64 || event > 4 || (event == 4 && ticket == 0) {
        return None;
    }
    if flags & LIVE == 0 {
        return Some(Retired);
    }
    let pending = flags & PENDING != 0;
    Some(match event {
        0 if pending => Join,
        0 => Schedule,
        1 if pending => Drain,
        1 | 2 => Write,
        3 if pending => Drain,
        3 if flags & EXTERNAL_CHANGES != 0 || failed > published => Write,
        3 => Wait,
        4 if flags & STAGED != 0 || ticket <= published => Wait,
        4 if flags & SUCCESS != 0 => Publish,
        4 if flags & CLAIMED != 0 && ticket > failed => Retry,
        _ => Wait,
    })
}

#[test]
fn lifecycle_retries_failed_deferred_edits_only_until_a_covering_write() {
    use SaveAction::*;
    assert_eq!(save_action(0, 1, 0, 0, 0), Some(Schedule));
    assert_eq!(save_action(0, 3, 0, 0, 0), Some(Join));
    assert_eq!(save_action(1, 3, 0, 0, 0), Some(Drain));
    assert_eq!(save_action(2, 3, 0, 0, 0), Some(Write));
    assert_eq!(save_action(3, 3, 0, 0, 0), Some(Drain));
    assert_eq!(save_action(4, 17, 1, 0, 0), Some(Retry));
    assert_eq!(save_action(4, 17, 1, 2, 0), Some(Wait));
    assert_eq!(save_action(4, 9, 2, 0, 1), Some(Publish));
    assert_eq!(save_action(4, 41, 2, 0, 1), Some(Wait));
    assert_eq!(save_action(3, 1, 0, 0, 1), Some(Write));
    assert_eq!(save_action(3, 1, 0, 2, 1), Some(Wait));
    assert_eq!(save_action(4, 24, 2, 0, 1), Some(Retired));
    assert_eq!(save_action(4, 1, 0, 0, 0), None);
}
