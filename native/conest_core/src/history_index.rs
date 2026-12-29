//! A bounded projection of eligible history timestamps into row ordinals.
//! Inputs and output are borrowed only during construction. No text, device
//! identifiers, cursor values, or application handles enter this index.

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
