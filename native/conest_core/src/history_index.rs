//! A bounded projection of eligible history timestamps into row ordinals.
//! The sorted projection retains no identifiers, cursor values or handles.
//! Message ids are borrowed only to resolve a touched equal-time run.

use std::cmp::Reverse;

pub const MAX_ROWS: usize = 100_000;
pub const EXCLUDED: i64 = i64::MIN;
const MAX_MICROS: i64 = 8_640_000_000_000_000_000;

#[derive(Debug, PartialEq, Eq)]
pub struct HistoryOrder {
    pub length: usize,
    /// Equal-time runs still need the deployed UTF-16 message-id order.
    pub ties: bool,
}

/// Retain the original ordinal for equal timestamps. The caller uses that
/// ordinal as its final tie break when multiple rows share the same id.
pub fn order(timestamps: &[i64], ordinals: &mut [u32]) -> Option<HistoryOrder> {
    if timestamps.len() > MAX_ROWS || ordinals.len() < timestamps.len() {
        return None;
    }
    let mut length = 0;
    for (row, &stamp) in timestamps.iter().enumerate() {
        if stamp == EXCLUDED {
            continue;
        }
        if !(-MAX_MICROS..=MAX_MICROS).contains(&stamp) {
            return None;
        }
        ordinals[length] = row as u32;
        length += 1;
    }
    let result = &mut ordinals[..length];
    if let Some(ties) = history_runs(timestamps, result) {
        return Some(HistoryOrder { length, ties });
    }
    result.sort_unstable_by_key(|&row| (Reverse(timestamps[row as usize]), row));
    let ties = result
        .windows(2)
        .any(|pair| timestamps[pair[0] as usize] == timestamps[pair[1] as usize]);
    Some(HistoryOrder { length, ties })
}

// An oldest-first conversation may be followed by older pages, which
// arrive newest first. Check both runs before touching the ordinals so
// overlapping or unordered pages can still use the full sort.
fn history_runs(timestamps: &[i64], rows: &mut [u32]) -> Option<bool> {
    let Some(&head) = rows.first() else {
        return Some(false);
    };
    let first = timestamps[head as usize];
    let mut previous = first;
    let mut prefix_ties = false;
    let mut split = rows.len();
    for (offset, &row) in rows[1..].iter().enumerate() {
        let stamp = timestamps[row as usize];
        if stamp < previous {
            split = offset + 1;
            break;
        }
        prefix_ties |= stamp == previous;
        previous = stamp;
    }
    // After reversal the first input stamp borders the appended rows.
    let mut last = first;
    let mut tail_ties = false;
    for &row in &rows[split..] {
        let stamp = timestamps[row as usize];
        if stamp > last {
            return None;
        }
        tail_ties |= stamp == last;
        last = stamp;
    }
    if previous > first {
        let prefix = &mut rows[..split];
        prefix.reverse();
        if prefix_ties {
            for group in
                prefix.chunk_by_mut(|&a, &b| timestamps[a as usize] == timestamps[b as usize])
            {
                group.reverse();
            }
        }
    }
    Some(prefix_ties || tail_ties)
}

/// At most two MiB of UTF-16 input for a single touched run. No decoded
/// strings or identifiers are retained. Run ordinals start in source order.
pub const MAX_ID_UNITS: usize = 1 << 20;
pub const DUPLICATE: u32 = 1 << 31;

/// Permute one equal-time run by descending UTF-16 code units, including
/// unpaired surrogates. Exact repeats remain in ordinal order for digests.
/// Distinct pages keep only the first unmarked row of each group.
pub fn order_ids(units: &[u16], ends: &[u32], positions: &mut [u32]) -> Option<usize> {
    let n = ends.len();
    if !(2..=MAX_ROWS).contains(&n)
        || units.len() > MAX_ID_UNITS
        || positions.len() != n
        || ends[n - 1] as usize != units.len()
        || !ends.is_sorted()
    {
        return None;
    }
    let id = |pos: u32| {
        let i = pos as usize;
        let begin = if i == 0 { 0 } else { ends[i - 1] as usize };
        &units[begin..ends[i] as usize]
    };
    for (i, slot) in positions.iter_mut().enumerate() {
        *slot = i as u32;
    }
    positions.sort_unstable_by(|&a, &b| id(b).cmp(id(a)).then(a.cmp(&b)));
    // Mark backwards to keep every comparison against the original index.
    for i in (1..n).rev() {
        if id(positions[i]) == id(positions[i - 1]) {
            positions[i] |= DUPLICATE;
        }
    }
    Some(n)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn out_of_order_pre_epoch_and_equal_instants_keep_original_ordinals() {
        let mut output = [0; 8];
        let stamps = [5, -2, 5, EXCLUDED, 0, MAX_MICROS, -MAX_MICROS, 5];
        let result = order(&stamps, &mut output).unwrap();
        assert!(result.ties);
        assert_eq!(&output[..result.length], &[5, 0, 2, 7, 4, 1, 6]);
    }

    #[test]
    fn exact_utf16_ties_with_empty_and_repeated_ids() {
        let ids = [0xd83d, 0xde00, 0xe000, 0xd800, 0xd83d, 0xde00, 0xd800];
        let mut out = [0; 7];
        let ends = [0, 2, 3, 4, 6, 6, 7];
        assert_eq!(order_ids(&ids, &ends, &mut out), Some(7));
        assert_eq!(
            out,
            [2, 1, 4 | DUPLICATE, 3, 6 | DUPLICATE, 0, 5 | DUPLICATE]
        );
        assert_eq!(order_ids(&[], &[0; 7], &mut out), Some(7));
        assert_eq!(out[0], 0);
        assert!(out[1..].iter().all(|i| i & DUPLICATE != 0));
        assert!(order_ids(&ids, &[0, 2, 3, 4, 6, 5, 7], &mut out).is_none());
        assert!(order_ids(&ids[..6], &ends, &mut out).is_none());
        assert!(order_ids(&ids, &ends, &mut out[..6]).is_none());
    }

    #[test]
    fn bounds_and_empty_projections() {
        let mut output = [0; 3];
        assert!(order(&[0; 4], &mut output).is_none());
        assert!(order(&[MAX_MICROS + 1], &mut output).is_none());
        assert!(order(&[-MAX_MICROS - 1], &mut output).is_none());
        assert!(order(&vec![0; MAX_ROWS + 1], &mut vec![0; MAX_ROWS + 1]).is_none());
        assert_eq!(
            order(&[EXCLUDED; 3], &mut output),
            Some(HistoryOrder {
                length: 0,
                ties: false
            })
        );
    }

    #[test]
    fn large_reverse_order_is_exact_and_unique() {
        let timestamps: Vec<i64> = (0..MAX_ROWS as i64).collect();
        let mut output = vec![0; MAX_ROWS];
        let result = order(&timestamps, &mut output).unwrap();
        assert!(!result.ties);
        assert_eq!(result.length, MAX_ROWS);
        assert!(output.into_iter().eq((0..MAX_ROWS as u32).rev()));
    }

    #[test]
    fn every_short_sparse_order_matches_a_stable_timestamp_sort() {
        const KEYS: [i64; 4] = [EXCLUDED, -MAX_MICROS, 0, MAX_MICROS];
        for code in 0..4usize.pow(7) {
            let stamps = std::array::from_fn::<_, 7, _>(|i| KEYS[(code >> (2 * i)) & 3]);
            let mut expected: Vec<_> = (0..stamps.len() as u32)
                .filter(|&i| stamps[i as usize] != EXCLUDED)
                .collect();
            expected.sort_by_key(|&i| Reverse(stamps[i as usize]));
            let ties = KEYS[1..]
                .iter()
                .any(|key| stamps.iter().filter(|&stamp| stamp == key).count() > 1);
            let mut output = [u32::MAX; 9];
            let result = order(&stamps, &mut output).unwrap();
            assert_eq!(result.length, expected.len(), "{stamps:?}");
            assert_eq!(result.ties, ties, "{stamps:?}");
            assert_eq!(&output[..result.length], expected.as_slice(), "{stamps:?}");
            assert!(output[result.length..].iter().all(|&row| row == u32::MAX));
        }
    }

    #[test]
    fn appended_pages_check_the_join_and_the_entire_tail_before_reversal() {
        let original = [0, 1, 2, 3, 4, 5];
        let mut rows = original;
        assert_eq!(history_runs(&[2, 3, 4, 2, 1, 0], &mut rows), Some(true));
        assert_eq!(rows, [2, 1, 0, 3, 4, 5]);
        for stamps in [[2, 3, 4, 3, 1, 0], [2, 3, 4, 1, 0, 1]] {
            let mut rows = original;
            assert_eq!(history_runs(&stamps, &mut rows), None);
            assert_eq!(rows, original);
        }
    }

    #[test]
    fn oldest_first_pages_keep_each_tied_run_in_original_order_at_the_limit() {
        let stamps: Vec<_> = (0..MAX_ROWS)
            .map(|row| {
                if row % 5 == 2 {
                    EXCLUDED
                } else {
                    (row / 5) as i64
                }
            })
            .collect();
        let mut output = vec![0; MAX_ROWS];
        let result = order(&stamps, &mut output).unwrap();
        assert!(result.ties);
        let expected = (0..(MAX_ROWS / 5) as u32)
            .rev()
            .flat_map(|group| [0, 1, 3, 4].map(|offset| group * 5 + offset));
        assert!(output[..result.length].iter().copied().eq(expected));
    }
}

/// A read is a prefix of one timeline. Unordered stored rows need no
/// sorting when their primary keys fully determine the boundary, the
/// newest read and each sender's newest read. The caller retains messages.
pub const READ_BATCH: usize = 512;
pub const READ_SENDERS: usize = 256;
pub const READ_HEADER: usize = 6;
pub const READ_LANE: usize = 3;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReadFold {
    Applied,
    CompareTimeline,
}

/// Row = timeline key, local arrival (EXCLUDED for outbound), sender slot,
/// journal/target flags. The six-word header retains row count, ordering,
/// target seen, latest key, one-based latest ordinal and the clamped local
/// mark. Each sender keeps first key, last key and one-based last ordinal.
/// A fallback discards this provisional state without publishing anything.
pub fn read_prefix(
    rows: &[[i64; 4]],
    state: &mut [i64],
    previous: i64,
    now: i64,
    through: i64,
) -> Option<ReadFold> {
    use ReadFold::*;
    let (meta, slots) = state.split_at_mut_checked(READ_HEADER)?;
    if rows.is_empty()
        || rows.len() > READ_BATCH
        || !slots.len().is_multiple_of(READ_LANE)
        || slots.len() > READ_SENDERS * READ_LANE
        || !(0..=i32::MAX as i64 - rows.len() as i64).contains(&meta[0])
        || !(0..=2).contains(&meta[1])
        || !(0..=1).contains(&meta[2])
        || !(0..=meta[0]).contains(&meta[4])
        || !(-MAX_MICROS..=MAX_MICROS).contains(&now)
        || (previous != EXCLUDED && !(-MAX_MICROS..=MAX_MICROS).contains(&previous))
    {
        return None;
    }
    if meta[0] == 0 {
        meta[5] = if through == EXCLUDED { now } else { EXCLUDED };
    }
    for &[key, arrival, sender, flags] in rows {
        if !(0..=3).contains(&flags)
            || key == EXCLUDED
            || (arrival != EXCLUDED && !(-MAX_MICROS..=MAX_MICROS).contains(&arrival))
        {
            return None;
        }
        let order = 1 + (flags & 1);
        if meta[1] != 0 && meta[1] != order {
            return Some(CompareTimeline);
        }
        meta[1] = order;
        meta[0] += 1;
        if flags & 2 != 0 {
            if meta[2] != 0 || through != key {
                return Some(CompareTimeline);
            }
            meta[2] = 1;
        } else if key == through {
            return Some(CompareTimeline);
        }
        if arrival <= previous || (through != EXCLUDED && key > through) {
            continue;
        }
        let i = usize::try_from(sender).ok()?.checked_mul(READ_LANE)?;
        let slot = slots.get_mut(i..)?.get_mut(..READ_LANE)?;
        if slot[2] == 0 {
            slot.copy_from_slice(&[key, key, meta[0]]);
        } else {
            slot[0] = slot[0].min(key);
            if slot[1] == key {
                return Some(CompareTimeline);
            }
            if slot[1] < key {
                slot[1] = key;
                slot[2] = meta[0];
            }
        }
        if meta[4] != 0 && meta[3] == key {
            return Some(CompareTimeline);
        }
        if meta[4] == 0 || meta[3] < key {
            meta[3] = key;
            meta[4] = meta[0];
        }
        meta[5] = meta[5].max(arrival.min(now));
    }
    Some(Applied)
}

#[cfg(test)]
mod read_prefix_tests {
    use super::{ReadFold::*, *};

    #[test]
    fn read_up_to_a_journal_position_with_local_arrival_and_individual_recipients() {
        let mut state = [0; READ_HEADER + READ_LANE * 2];
        let first = [[8, 999, 0, 1], [3, 10, 0, 1], [4, 8, 1, 1]];
        let rest = [[2, 20, 0, 1], [6, 9, 0, 3], [5, EXCLUDED, 0, 1]];
        assert_eq!(read_prefix(&first, &mut state, 7, 17, 6), Some(Applied));
        assert_eq!(read_prefix(&rest, &mut state, 7, 17, 6), Some(Applied));
        assert_eq!(state, [6, 2, 1, 6, 5, 17, 2, 6, 5, 4, 4, 3]);
    }

    #[test]
    fn mixed_order_tied_boundary_and_duplicate_target_retain_existing_comparison() {
        for other in [[3, 1, 0, 0], [1, 1, 0, 1], [4, 1, 0, 2]] {
            let mut state = [0; READ_HEADER + READ_LANE];
            assert_eq!(
                read_prefix(&[[3, 1, 0, 2], other], &mut state, EXCLUDED, 5, 3),
                Some(CompareTimeline)
            );
        }
    }

    #[test]
    fn unrestricted_read_can_advance_an_empty_inbox_without_receipts() {
        let mut state = [0; READ_HEADER];
        assert_eq!(
            read_prefix(&[[1, EXCLUDED, 0, 0]], &mut state, EXCLUDED, -4, EXCLUDED),
            Some(Applied)
        );
        assert_eq!(state[4], 0);
        assert_eq!(state[5], -4);
        assert_eq!(
            read_prefix(&[[1, 1, i64::MAX, 0]], &mut state, EXCLUDED, 0, 1),
            Some(CompareTimeline)
        );
        assert_eq!(
            read_prefix(&[[1, 1, i64::MAX, 0]], &mut state, EXCLUDED, 0, EXCLUDED),
            None
        );
    }
}

/// The host proves the first matching ID against the exact immutable list
/// (or a full scan for mutable rows) before asking for a write. Replacements
/// remove every duplicate ID and append the new row. Only a genuine append
/// may transfer a cached prefix to the new snapshot.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Mutation {
    Idle,
    CopyAppend,
    ShareAppend,
    Replace,
    Remove,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Arrival {
    Supplied,
    Existing,
    Local,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct HistoryChange {
    pub mutation: Mutation,
    pub arrival: Arrival,
    pub mirror: bool,
}

#[derive(Clone, Copy, Debug)]
pub struct HistoryWrite {
    pub group: bool,
    pub immutable: bool,
    pub outbound: bool,
    pub supplied_arrival: bool,
    pub previous_arrival: bool,
    pub body_changed: bool,
    pub deletion_changed: bool,
    pub edit_changed: bool,
    pub reactions_changed: bool,
}

impl HistoryWrite {
    pub fn plan(self, length: i64, found: i64, remove: bool) -> Option<HistoryChange> {
        use Arrival::*;
        use Mutation::*;
        if length < 0 || !(-1..length).contains(&found) || (found < 0 && self.previous_arrival) {
            return None;
        }
        let existing = found >= 0;
        let mutation = match (remove, existing) {
            (true, false) => Idle,
            (true, true) => Remove,
            (false, true) => Replace,
            (false, false) if self.immutable && length >= 64 => ShareAppend,
            (false, false) => CopyAppend,
        };
        let arrival = if remove || self.outbound || self.supplied_arrival {
            Supplied
        } else if self.previous_arrival {
            Existing
        } else if existing {
            // Legacy rows without an arrival used their original creation
            // time. Replacing a caption or receipt must not make it unread.
            Supplied
        } else {
            Local
        };
        Some(HistoryChange {
            mutation,
            arrival,
            mirror: !remove
                && self.group
                && (!existing
                    || self.body_changed
                    || self.deletion_changed
                    || self.edit_changed
                    || self.reactions_changed),
        })
    }
}

#[test]
fn mutations_distinguish_new_arrivals_receipt_only_updates_and_replacements() {
    use Arrival::*;
    use Mutation::*;
    let input = HistoryWrite {
        group: true,
        immutable: true,
        outbound: false,
        supplied_arrival: false,
        previous_arrival: false,
        body_changed: false,
        deletion_changed: false,
        edit_changed: false,
        reactions_changed: false,
    };
    assert_eq!(
        input.plan(64, -1, false),
        Some(HistoryChange {
            mutation: ShareAppend,
            arrival: Local,
            mirror: true
        })
    );
    assert_eq!(input.plan(63, -1, false).unwrap().mutation, CopyAppend);
    assert_eq!(
        HistoryWrite {
            immutable: false,
            ..input
        }
        .plan(128, -1, false)
        .unwrap()
        .mutation,
        CopyAppend
    );
    assert_eq!(
        input.plan(64, 0, false),
        Some(HistoryChange {
            mutation: Replace,
            arrival: Supplied,
            mirror: false
        })
    );
    let updated = HistoryWrite {
        previous_arrival: true,
        edit_changed: true,
        ..input
    };
    assert_eq!(
        updated.plan(64, 0, false),
        Some(HistoryChange {
            mutation: Replace,
            arrival: Existing,
            mirror: true
        })
    );
    assert_eq!(updated.plan(64, -1, false), None);
    assert_eq!(updated.plan(64, 64, false), None);
    assert_eq!(input.plan(64, -1, true).unwrap().mutation, Idle);
    assert_eq!(input.plan(64, 4, true).unwrap().mutation, Remove);
}

/// A decrypted deletion may precede the original. A peer can affect only its
/// own direct row. Retiring a profile may hide its exact old row in memory,
/// but must never persist changes or withdraw another owner's sync jobs.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DirectDeletion {
    Ignore,
    Remember,
    Remove,
    Withdraw,
    Retire,
}

#[derive(Clone, Copy, Debug)]
pub struct DeletionControl {
    pub active: bool,
    pub retiring: bool,
    pub sender_bound: bool,
    pub present: bool,
    pub matching: bool,
    pub same_record: bool,
    pub linked: bool,
}

impl DeletionControl {
    pub fn plan(self) -> DirectDeletion {
        use DirectDeletion::*;
        if !self.sender_bound || self.active == self.retiring {
            return Ignore;
        }
        if !self.present {
            return if self.active { Remember } else { Ignore };
        }
        if !self.matching {
            return Ignore;
        }
        match (self.retiring, self.same_record, self.linked) {
            (true, true, _) => Retire,
            (true, false, _) => Ignore,
            (false, true, false) => Withdraw,
            _ => Remove,
        }
    }
}

#[cfg(test)]
mod deletion_tests {
    use super::{DeletionControl, DirectDeletion::*};

    #[test]
    fn only_a_current_bound_sender_can_leave_evidence() {
        let mut row = DeletionControl {
            active: true,
            retiring: false,
            sender_bound: true,
            present: false,
            matching: false,
            same_record: true,
            linked: false,
        };
        assert_eq!(row.plan(), Remember);
        row.present = true;
        assert_eq!(row.plan(), Ignore);
        row.matching = true;
        assert_eq!(row.plan(), Withdraw);
        row.linked = true;
        assert_eq!(row.plan(), Remove);
        row.linked = false;
        row.same_record = false;
        assert_eq!(row.plan(), Remove);
        row.active = false;
        assert_eq!(row.plan(), Ignore);
        row.retiring = true;
        assert_eq!(row.plan(), Ignore);
        row.same_record = true;
        assert_eq!(row.plan(), Retire);
        row.sender_bound = false;
        assert_eq!(row.plan(), Ignore);
        row.present = false;
        assert_eq!(row.plan(), Ignore);
    }
}

/// A repeated envelope never extends its replay window. An authenticated
/// digest does move to the back, even when replacing an older copy of the
/// same ID. The owner supplies a membership bit, never the ID or payload.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Observation {
    Duplicate,
    Insert,
    Refresh,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct LedgerChange {
    pub observation: Observation,
    pub expire: u32,
    pub compact: bool,
}

pub fn observe(
    length: u32,
    capacity: u32,
    edits: u32,
    digest: bool,
    known: bool,
) -> Option<LedgerChange> {
    use Observation::*;
    if known && length == 0 || !digest && edits != 0 {
        return None;
    }
    if known && !digest {
        return Some(LedgerChange {
            observation: Duplicate,
            expire: 0,
            compact: false,
        });
    }
    let next = if known {
        length
    } else {
        length.checked_add(1)?
    };
    // A seen window overflows in chunks. A digest cache has no slack:
    // retiring an extra entry would unnecessarily discard an ACK proof.
    let expire = if next <= capacity {
        0
    } else if digest {
        next - capacity
    } else {
        next - (capacity - capacity / 10)
    };
    Some(LedgerChange {
        observation: if known { Refresh } else { Insert },
        expire,
        // Large legacy inputs are normalized in one pass. Otherwise a
        // small overlay contains just the touched records of the snapshot.
        compact: digest && (edits >= 128 || expire > 1),
    })
}

#[cfg(test)]
mod ledger_tests {
    use super::{Observation::*, observe};

    #[test]
    fn seen_duplicates_never_move_the_fifo_boundary() {
        let plan = |length, known| observe(length, 50, 0, false, known).unwrap();
        assert_eq!(plan(49, false).observation, Insert);
        assert_eq!(plan(49, false).expire, 0);
        assert_eq!(plan(50, true).observation, Duplicate);
        assert_eq!(plan(50, true).expire, 0);
        assert_eq!(plan(50, false).expire, 6);
        assert_eq!(plan(70, false).expire, 26);
        assert_eq!(observe(0, 0, 0, false, false).unwrap().expire, 1);
    }

    #[test]
    fn only_a_digest_can_refresh_an_existing_id() {
        let plan = |length, edits, known| observe(length, 4096, edits, true, known).unwrap();
        assert_eq!(plan(4096, 0, true).observation, Refresh);
        assert_eq!(plan(4096, 0, true).expire, 0);
        assert_eq!(plan(4096, 0, false).expire, 1);
        assert!(!plan(4096, 127, false).compact);
        assert!(plan(4096, 128, false).compact);
        assert_eq!(plan(5000, 3, true).expire, 904);
        assert!(plan(5000, 3, false).compact);
    }

    #[test]
    fn impossible_ledger_shapes_are_rejected() {
        assert!(observe(0, 2, 0, true, true).is_none());
        assert!(observe(1, 2, 1, false, false).is_none());
        assert!(observe(u32::MAX, 1, 0, false, false).is_none());
    }
}

/// Restoring an old snapshot moves a future read boundary back to this
/// device's clock while retaining which side of it each arrival occupied.
/// Imported history is already read, but cannot consume a live unread row.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReadClock {
    RestoreMark,
    RestoreArrival,
    Import,
}

pub fn adjust_clock(event: ReadClock, previous: i64, candidate: i64, edge: i64) -> Option<i64> {
    let valid = |time| (-MAX_MICROS..=MAX_MICROS).contains(&time);
    if !valid(candidate)
        || (previous != EXCLUDED && !valid(previous))
        || (edge != EXCLUDED && !valid(edge))
    {
        return None;
    }
    let time = match event {
        ReadClock::RestoreMark => {
            if edge != EXCLUDED {
                return None;
            }
            if previous > candidate {
                candidate
            } else {
                EXCLUDED
            }
        }
        ReadClock::RestoreArrival => {
            if edge == EXCLUDED {
                return None;
            }
            if candidate <= edge {
                EXCLUDED
            } else if candidate <= previous {
                edge
            } else {
                // A later representable arrival proves this cannot overflow.
                edge + 1
            }
        }
        ReadClock::Import => {
            let limit = if edge == EXCLUDED || edge > candidate {
                candidate
            } else if edge == -MAX_MICROS {
                return Some(EXCLUDED);
            } else {
                edge - 1
            };
            if limit > previous { limit } else { EXCLUDED }
        }
    };
    Some(time)
}

#[cfg(test)]
mod read_clock_tests {
    use super::{EXCLUDED, MAX_MICROS, ReadClock::*, adjust_clock};

    #[test]
    fn rollback_keeps_the_unread_boundary_and_handles_the_last_instant() {
        assert_eq!(adjust_clock(RestoreMark, 9, 5, EXCLUDED), Some(5));
        assert_eq!(
            adjust_clock(RestoreMark, EXCLUDED, 5, EXCLUDED),
            Some(EXCLUDED)
        );
        assert_eq!(adjust_clock(RestoreArrival, 9, 9, 5), Some(5));
        assert_eq!(adjust_clock(RestoreArrival, 9, 10, 5), Some(6));
        assert_eq!(adjust_clock(RestoreArrival, EXCLUDED, 1, -3), Some(-2));
        assert_eq!(
            adjust_clock(RestoreArrival, 0, MAX_MICROS, MAX_MICROS),
            Some(EXCLUDED)
        );
        assert_eq!(adjust_clock(RestoreArrival, 0, 1, EXCLUDED), None);
    }

    #[test]
    fn imports_stop_before_unread_and_never_advance_from_an_impossible_date() {
        assert_eq!(adjust_clock(Import, 1, 15, EXCLUDED), Some(15));
        assert_eq!(adjust_clock(Import, 1, 15, 15), Some(14));
        assert_eq!(adjust_clock(Import, 1, 15, 2), Some(EXCLUDED));
        assert_eq!(
            adjust_clock(Import, EXCLUDED, 15, -MAX_MICROS),
            Some(EXCLUDED)
        );
        assert_eq!(
            adjust_clock(Import, EXCLUDED, MAX_MICROS + 1, EXCLUDED),
            None
        );
    }
}

/// The vault did not retain the old wire kind. Even a complete match is
/// only a local display decision. It must never authorize data removal.
pub struct LegacyControl {
    pub direct: bool,
    pub paired: bool,
    pub own: bool,
    pub incoming: bool,
    pub seen: bool,
    pub plain: bool,
    pub legacy_file: bool,
    pub sending_file: bool,
    pub blocks: i64,
    pub progress: Option<(i64, i64)>,
}

impl LegacyControl {
    pub fn suppress(&self) -> bool {
        if !self.direct
            || !self.paired
            || self.own
            || !self.incoming
            || !self.seen
            || !self.plain
            || !self.legacy_file
            || self.blocks <= 0
        {
            return false;
        }
        // Either endpoint can request a pause. Only the receiver can
        // report the number of blocks of a file this device sent.
        match self.progress {
            Some((received, total)) => {
                self.sending_file && total == self.blocks && (0..=total).contains(&received)
            }
            None => true,
        }
    }
}

#[test]
fn historical_controls_require_a_seen_matching_legacy_transfer() {
    let mut row = LegacyControl {
        direct: true,
        paired: true,
        own: false,
        incoming: true,
        seen: true,
        plain: true,
        legacy_file: true,
        sending_file: true,
        blocks: 4,
        progress: Some((3, 4)),
    };
    assert!(row.suppress());
    row.progress = Some((4, 5));
    assert!(!row.suppress());
    row.progress = Some((5, 4));
    assert!(!row.suppress());
    row.progress = Some((4, 4));
    row.sending_file = false;
    assert!(!row.suppress());
    row.progress = None;
    assert!(row.suppress());
    row.own = true;
    assert!(!row.suppress());
    row.own = false;
    row.seen = false;
    assert!(!row.suppress());
}

/// The caller has verified the account statement and all device signatures.
/// A statement can refresh its own roster. Absorbing a separate contact and
/// its private timeline additionally requires the exact pair of device keys.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Join {
    Ignore,
    Add,
    Refresh,
    Absorb,
}

pub fn join_device(flags: u16) -> Option<Join> {
    const PRESENT: u16 = 1;
    const OUR_ANCHOR: u16 = 2;
    const RESERVED: u16 = 4;
    const AMBIGUOUS: u16 = 8;
    const UNAVAILABLE: u16 = 16;
    const OTHER_ANCHOR: u16 = 32;
    const ACCOUNT_CONFLICT: u16 = 64;
    const CHILDREN: u16 = 128;
    const KEY_MATCH: u16 = 256;
    if flags >= 512 {
        return None;
    }
    Some(
        if flags & (RESERVED | AMBIGUOUS | UNAVAILABLE | OTHER_ANCHOR | ACCOUNT_CONFLICT | CHILDREN)
            != 0
        {
            Join::Ignore
        } else if flags & PRESENT == 0 {
            if flags == 0 { Join::Add } else { Join::Ignore }
        } else if flags & OUR_ANCHOR != 0 {
            Join::Refresh
        } else if flags & KEY_MATCH != 0 {
            Join::Absorb
        } else {
            Join::Ignore
        },
    )
}

#[test]
fn signed_roster_never_consumes_an_unrelated_or_pending_chat() {
    use Join::*;
    assert_eq!(join_device(0), Some(Add));
    assert_eq!(join_device(1), Some(Ignore));
    assert_eq!(join_device(3), Some(Refresh));
    assert_eq!(join_device(257), Some(Absorb));
    for veto in [4, 8, 16, 32, 64, 128] {
        assert_eq!(join_device(257 | veto), Some(Ignore));
        assert_eq!(join_device(3 | veto), Some(Ignore));
    }
    assert_eq!(join_device(512), None);
}

/// Visible timeline ordinals, in ascending display order. The host still
/// compares complete journal identities for ties and mixed legacy rows.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Timeline {
    Ordered(usize),
    Compare,
}

pub fn timeline(rows: &[[i64; 2]], ordinals: &mut [u32]) -> Option<Timeline> {
    if rows.len() > MAX_ROWS || ordinals.len() < rows.len() {
        return None;
    }
    let mut mode = 0;
    let mut count = 0;
    let mut previous = None;
    let mut sorted = true;
    for (index, &[kind, key]) in rows.iter().enumerate() {
        if kind == 0 {
            continue;
        }
        if !(1..=3).contains(&kind) {
            return None;
        }
        if mode != 0 && mode != kind {
            return Some(Timeline::Compare);
        }
        mode = kind;
        if previous == Some(key) {
            return Some(Timeline::Compare);
        }
        sorted &= previous.is_none_or(|last| key > last);
        previous = Some(key);
        ordinals[count] = index as u32;
        count += 1;
    }
    if !sorted {
        let visible = &mut ordinals[..count];
        visible.sort_unstable_by_key(|&row| rows[row as usize][1]);
        if visible
            .windows(2)
            .any(|pair| rows[pair[0] as usize][1] == rows[pair[1] as usize][1])
        {
            return Some(Timeline::Compare);
        }
    }
    Some(Timeline::Ordered(count))
}

#[test]
fn timeline_filters_before_checking_order_and_never_resolves_ties_by_ordinal() {
    use Timeline::*;
    let mut out = [0; 5];
    assert_eq!(
        timeline(&[[3, 5], [0, 5], [3, -3], [3, i64::MAX], [3, 0]], &mut out),
        Some(Ordered(4))
    );
    assert_eq!(&out[..4], &[2, 4, 0, 3]);
    assert_eq!(timeline(&[[1, 0], [1, 2], [1, 0]], &mut out), Some(Compare));
    assert_eq!(timeline(&[[3, 0], [2, 1]], &mut out), Some(Compare));
    assert_eq!(timeline(&[[3, 0], [3, 0]], &mut out), Some(Compare));
    assert_eq!(timeline(&[[0, 1], [0, 2]], &mut out), Some(Ordered(0)));
    assert_eq!(timeline(&[[1, 5]], &mut []), None);
    assert_eq!(timeline(&[[4, 5]], &mut out), None);
}

/// A panel can only advance to a currently held, visible inbound revision.
/// A platform action can also dismiss an empty contact notification before
/// the first message has been indexed. It must not synthesize a read mark.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReadBoundary {
    Ignore,
    Dismiss,
    Mark,
}

pub fn read_boundary(flags: u8) -> Option<ReadBoundary> {
    const INBOUND: u8 = 1;
    const VISIBLE: u8 = 2;
    const HELD: u8 = 4;
    const SAME_REVISION: u8 = 8;
    const EMPTY: u8 = 16;
    const LOCAL_NOTICE: u8 = 32;
    if flags >= 64 {
        return None;
    }
    Some(if flags & (INBOUND | VISIBLE) != INBOUND | VISIBLE {
        ReadBoundary::Ignore
    } else if flags & EMPTY != 0 && flags & (HELD | SAME_REVISION) == 0 && flags & LOCAL_NOTICE != 0
    {
        ReadBoundary::Dismiss
    } else if flags & (EMPTY | HELD | SAME_REVISION) == HELD | SAME_REVISION {
        ReadBoundary::Mark
    } else {
        ReadBoundary::Ignore
    })
}

#[test]
fn only_visible_current_rows_can_advance_a_read_boundary() {
    use ReadBoundary::*;
    for flags in 0..64 {
        let expected = match flags {
            15 | 47 => Mark,
            51 => Dismiss,
            _ => Ignore,
        };
        assert_eq!(read_boundary(flags), Some(expected));
    }
    assert_eq!(read_boundary(64), None);
}
