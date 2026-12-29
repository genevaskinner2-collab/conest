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
