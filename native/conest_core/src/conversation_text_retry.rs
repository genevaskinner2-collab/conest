//! Text retry scans see anonymous direct rows or individual group recipients.
//! Neither a cached candidate nor a due slot grants permission to send.

use crate::receipts::{TextRetry, text_retry};

pub const BATCH: usize = 512;
pub const DUE_FIELDS: usize = 3;
const STATE: u16 = 7;
const OUTBOUND: u16 = 8;
const PLAIN_MATRIX: u16 = 16;
const FILE: u16 = 32;

/// The low five bits match the direct delivery counters. A direct attachment
/// and a group file have independent transfer queues. Group delivery uses
/// the individual member's state even when the aggregate is already final.
pub fn candidates(rows: &mut [u16], group: bool) -> Option<usize> {
    if !(1..=BATCH).contains(&rows.len()) {
        return None;
    }
    let mut count = 0;
    for slot in 0..rows.len() {
        let word = rows[slot];
        if word > 63 {
            return None;
        }
        let state = (word & STATE) as u8;
        if text_retry(state, 0, 0, false, true)? == TextRetry::Send
            && word & (OUTBOUND | FILE) == OUTBOUND
            && (group || word & PLAIN_MATRIX == 0)
        {
            rows[count] = slot as u16;
            count += 1;
        }
    }
    Some(count)
}

/// Each triple carries state and handoff, attempt count and signed elapsed
/// microseconds. Only the leading word of each output triple is significant.
/// All deadlines stay independent even when multiple rows share a peer.
pub fn due(rows: &mut [[i64; DUE_FIELDS]], force: bool) -> Option<usize> {
    if !(1..=BATCH).contains(&rows.len()) {
        return None;
    }
    let mut count = 0;
    for slot in 0..rows.len() {
        let [flags, attempts, elapsed] = rows[slot];
        if !(0..=15).contains(&flags) {
            return None;
        }
        let state = (flags & 7) as u8;
        if text_retry(state, attempts, elapsed, flags & 8 != 0, force)? == TextRetry::Send {
            rows[count][0] = slot as i64;
            count += 1;
        }
    }
    Some(count)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_outbound_unconfirmed_texts_are_retryable() {
        let mut words = [0, 8, 9, 10, 11, 12, 13, 14, 24, 40, 56, 1, 2];
        let mut direct = words;
        assert_eq!(candidates(&mut direct, false), Some(3));
        assert_eq!(&direct[..3], &[1, 2, 3]);
        assert_eq!(candidates(&mut words, true), Some(4));
        assert_eq!(&words[..4], &[1, 2, 3, 8]);
    }

    #[test]
    fn due_rows_respect_independent_handoffs_clocks_and_terminal_states() {
        let mut rows = [
            [0, 0, 4_999_999],
            [0, 0, 5_000_000],
            [1, 1, 8_000_000],
            [9, 1, 8_000_000],
            [10, 2, 29_999_999],
            [2, i64::MAX, 300_000_000],
            [0, 1, i64::MIN],
            [3, 0, i64::MAX],
            [12, 0, i64::MAX],
            [5, 0, i64::MAX],
            [6, 0, i64::MAX],
        ];
        let mut normal = rows;
        assert_eq!(due(&mut normal, false), Some(3));
        assert_eq!(
            normal[..3].iter().map(|r| r[0]).collect::<Vec<_>>(),
            [1, 3, 5]
        );
        assert_eq!(due(&mut rows, true), Some(7));
        assert!(rows[..7].iter().enumerate().all(|(i, r)| r[0] == i as i64));
    }

    #[test]
    fn invalid_rows_never_authorize_a_partial_prefix() {
        assert_eq!(candidates(&mut [8, 7], true), None);
        assert_eq!(candidates(&mut [8, 64], false), None);
        assert_eq!(candidates(&mut [8; BATCH + 1], true), None);
        assert_eq!(candidates(&mut [8; BATCH], false), Some(BATCH));
        for invalid in [[0, -1, 0], [15, 1, 0], [-1, 0, 0], [16, 0, 0]] {
            assert_eq!(due(&mut [[0, 1, 0], invalid], true), None);
        }
        assert_eq!(due(&mut [[0, 0, -1]; BATCH], true), Some(BATCH));
        assert_eq!(due(&mut [[0, 0, -1]; BATCH + 1], true), None);
    }
}
