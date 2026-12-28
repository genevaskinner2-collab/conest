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
    result.sort_unstable_by_key(|&row| (Reverse(timestamps[row as usize]), row));
    let ties = result
        .windows(2)
        .any(|pair| timestamps[pair[0] as usize] == timestamps[pair[1] as usize]);
    Some(HistoryOrder { length, ties })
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
}
