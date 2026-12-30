//! A linked history page is already read on its source. Its newest arrival
//! can advance this device's mark, but never through an existing unread row.

use crate::history_index::{EXCLUDED, ReadClock, adjust_clock};

pub const BATCH: usize = 512;
pub const HEADER: usize = 3;
pub const SCAN: i32 = 1 << 10;
pub const COMPLETE: i32 = 1 << 11;

/// State holds the newest imported arrival, the earliest live unread
/// arrival and a provisional mark. The low ten output bits identify the
/// winning timestamp on this page (one based) so the host can retain its
/// original UTC/local representation on ties.
pub fn advance(data: &mut [i64], read: i64, live: bool, cached: bool) -> Option<i32> {
    let (state, times) = data.split_at_mut_checked(HEADER)?;
    if times.is_empty() || times.len() > BATCH || live && cached {
        return None;
    }
    let valid = |time| (-8_640_000_000_000_000_000..=8_640_000_000_000_000_000).contains(&time);
    if read != EXCLUDED && !valid(read)
        || state[0] != EXCLUDED && !valid(state[0])
        || state[1] != EXCLUDED && (!valid(state[1]) || state[1] <= read)
        || live && state[0] <= read
        || !live && !cached && state[1] != EXCLUDED
    {
        return None;
    }
    let mut selected = 0;
    for (i, &arrival) in times.iter().enumerate() {
        if live && arrival == EXCLUDED {
            continue;
        }
        if !valid(arrival) {
            return None;
        }
        if live {
            if arrival <= read || (state[1] != EXCLUDED && arrival >= state[1]) {
                continue;
            }
            state[1] = arrival;
        } else {
            if arrival <= state[0] {
                continue;
            }
            state[0] = arrival;
        }
        selected = i as i32 + 1;
    }
    state[2] = adjust_clock(ReadClock::Import, read, state[0], state[1])?;
    // Nothing earlier than the first possible unread microsecond can
    // change the result. The host can stop reading at a page boundary.
    let floor = (read + 1).max(-8_640_000_000_000_000_000);
    if cached || state[1] == floor {
        selected |= COMPLETE;
    } else if state[0] > read {
        selected |= SCAN;
    }
    Some(selected)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn out_of_order_arrivals_keep_the_first_tie_and_the_live_unread_edge() {
        let mut rows = [EXCLUDED, EXCLUDED, EXCLUDED, 9, 15, 15, 3];
        assert_eq!(advance(&mut rows, 4, false, false), Some(SCAN | 2));
        assert_eq!(&rows[..3], &[15, EXCLUDED, 15]);
        rows[3..].copy_from_slice(&[21, 21, 1, EXCLUDED]);
        assert_eq!(advance(&mut rows, 4, true, false), Some(SCAN | 1));
        assert_eq!(&rows[..3], &[15, 21, 15]);
        rows[3..].copy_from_slice(&[4, 9, 9, EXCLUDED]);
        assert_eq!(advance(&mut rows, 4, true, false), Some(SCAN | 2));
        assert_eq!(&rows[..3], &[15, 9, 8]);
        rows[3..].copy_from_slice(&[18, 8, 5, 5]);
        assert_eq!(advance(&mut rows, 4, true, false), Some(COMPLETE | 3));
        assert_eq!(&rows[..3], &[15, 5, EXCLUDED]);
    }

    #[test]
    fn an_exact_append_never_moves_the_prior_unread_minimum() {
        for read in -6..=5 {
            for first in (read + 1)..=8 {
                for newest in -8..=12 {
                    let mut state = [EXCLUDED, first, EXCLUDED, newest];
                    assert_eq!(advance(&mut state, read, false, true), Some(COMPLETE | 1));
                    let updated = read.max(state[2]);
                    assert!(updated < first);
                    assert!(newest <= updated || newest >= first);
                }
            }
        }
        let mut state = [EXCLUDED, EXCLUDED, EXCLUDED, 17];
        assert_eq!(advance(&mut state, 10, false, true), Some(COMPLETE | 1));
        assert_eq!(&state[..3], &[17, EXCLUDED, 17]);
    }

    #[test]
    fn rollback_and_ignored_rows_cannot_invent_an_earlier_mark() {
        let min = -8_640_000_000_000_000_000;
        let mut state = [EXCLUDED, EXCLUDED, EXCLUDED, min];
        assert_eq!(advance(&mut state, EXCLUDED, false, false), Some(SCAN | 1));
        assert_eq!(
            advance(&mut state, EXCLUDED, true, false),
            Some(COMPLETE | 1)
        );
        assert_eq!(state[2], EXCLUDED);
        assert_eq!(advance(&mut state, min, true, false), None);
        state = [EXCLUDED, EXCLUDED, EXCLUDED, 20];
        assert_eq!(advance(&mut state, 21, false, false), Some(1));
        assert_eq!(state[2], EXCLUDED);
        assert_eq!(advance(&mut state, 21, true, false), None);
        assert_eq!(advance(&mut [EXCLUDED; 4], 0, false, false), None);
        assert_eq!(advance(&mut [1, 0, 0, 1], 0, false, true), None);
        assert_eq!(
            advance(
                &mut [EXCLUDED, EXCLUDED, EXCLUDED, i64::MAX],
                0,
                false,
                false
            ),
            None
        );
    }
}
