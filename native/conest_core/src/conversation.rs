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

// Stable codes shared with the host's delivery adapter.
const PENDING: u8 = 0;
const LOCAL: u8 = 1;
const RELAYED: u8 = 2;
const DELIVERED: u8 = 3;
const READ: u8 = 4;
const CANCELED: u8 = 5;
const FAILED: u8 = 6;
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

#[cfg(test)]
mod tests {
    use super::*;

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
