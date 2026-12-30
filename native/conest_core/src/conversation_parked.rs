//! Project parked inbox metadata without retaining sender IDs or payloads.
//! Input is newest first. A duplicate lease must keep the original queue,
//! even if the corresponding entry is older than its current byte budget.

use crate::receipts::{ParkedAction, parked_action};

pub const BATCH: usize = 512;
pub const WIDTH: usize = 4;

#[derive(Debug, Eq, PartialEq)]
pub enum ParkedResult {
    Applied,
    Duplicate,
    Rejected,
}

/// With an incoming row, state[0] holds the running queue size and each
/// subsequent word belongs to one anonymous sender. A negative size seals
/// that budget against all older entries. An empty state only expires rows.
/// Each row is a sender slot, UTF-8 bytes, age in microseconds, replay count.
/// During admission slot zero is an exact copy of the incoming envelope.
pub fn retain(state: &mut [i64], rows: &mut [i64]) -> Option<ParkedResult> {
    if rows.is_empty()
        || rows.len() > WIDTH * BATCH
        || !rows.len().is_multiple_of(WIDTH)
        || state.len() == 1
    {
        return None;
    }
    let expire = state.is_empty();
    if !expire {
        if !(-1..=2 * 1024 * 1024).contains(&state[0]) {
            return None;
        }
        // The first row of a new admission must use the first sender and
        // cannot inherit a closed or nonempty budget from another call.
        if state[0] == 0 && (rows[0] != 1 || state[1] != 0) {
            return None;
        }
    }
    for row in rows.chunks_exact_mut(WIDTH) {
        let slot = usize::try_from(row[0]).ok()?;
        let (bytes, age, replays) = (row[1], row[2], row[3]);
        row[0] = 0;
        if expire || slot == 0 {
            if slot != 0 {
                return None;
            }
            if parked_action(bytes, age, replays, 0, 0)? == ParkedAction::Retain {
                if !expire {
                    return Some(ParkedResult::Duplicate);
                }
                row[0] = 1;
            }
            continue;
        }
        let used = *state.get(slot)?;
        let total = state[0];
        if used == -1 || total == -1 {
            continue;
        }
        match parked_action(bytes, age, replays, used, total)? {
            ParkedAction::Retain => {
                state[slot] += bytes;
                state[0] += bytes;
                row[0] = 1;
            }
            ParkedAction::Retire if total == 0 => return Some(ParkedResult::Rejected),
            ParkedAction::Retire => (),
            ParkedAction::SenderFull => state[slot] = -1,
            ParkedAction::QueueFull => state[0] = -1,
        }
    }
    Some(ParkedResult::Applied)
}

#[cfg(test)]
mod tests {
    use super::*;
    const DAY: i64 = 86_400_000_000;

    #[test]
    fn sender_overflow_keeps_the_newest_contiguous_prefix_across_chunks() {
        let mut state = [0; 3];
        let mut recent = [1, 65536, 0, 0].repeat(4);
        assert_eq!(retain(&mut state, &mut recent), Some(ParkedResult::Applied));
        let mut earlier = [1, 3, 0, 0, 2, 1, 0, 0, 1, 1, 0, 0];
        assert_eq!(
            retain(&mut state, &mut earlier),
            Some(ParkedResult::Applied)
        );
        assert_eq!(state, [262145, -1, 1]);
        assert_eq!([earlier[0], earlier[4], earlier[8]], [0, 1, 0]);
    }

    #[test]
    fn exhausted_queue_still_detects_a_valid_original_lease() {
        let mut state = [2_097_150, 0, 0];
        let mut rows = [1, 3, 0, 0, 2, 1, 0, 0, 0, 100, DAY, 0];
        assert_eq!(retain(&mut state, &mut rows), Some(ParkedResult::Applied));
        assert_eq!(state[0], -1);
        assert_eq!([rows[0], rows[4], rows[8]], [0, 0, 0]);
        assert_eq!(
            retain(&mut state, &mut [0, 100, -1, 2]),
            Some(ParkedResult::Duplicate)
        );
    }

    #[test]
    fn expiry_has_no_size_budget_and_cannot_renew_expired_rows() {
        let mut rows = [0, 65536, -123, 2].repeat(34);
        rows.extend([0, 5, DAY, 2, 0, 2, 0, 3, 0, 65537, 0, 0]);
        assert_eq!(retain(&mut [], &mut rows), Some(ParkedResult::Applied));
        assert!(
            rows[..34 * WIDTH]
                .chunks_exact(WIDTH)
                .all(|row| row[0] == 1)
        );
        assert!(
            rows[34 * WIDTH..]
                .chunks_exact(WIDTH)
                .all(|row| row[0] == 0)
        );
    }

    #[test]
    fn invalid_admission_never_grants_new_capacity() {
        assert_eq!(
            retain(&mut [0; 2], &mut [1, 0, 0, 0]),
            Some(ParkedResult::Rejected)
        );
        assert_eq!(retain(&mut [0; 2], &mut [0, 15, 0, 0]), None);
        assert_eq!(retain(&mut [0; 2], &mut [2, 3, 0, 0]), None);
        assert_eq!(retain(&mut [0, -1], &mut [1, 3, 0, 0]), None);
        assert_eq!(retain(&mut [1, 2], &mut [1, 8, 0, 0]), None);
        assert_eq!(retain(&mut [], &mut [0; WIDTH * (BATCH + 1)]), None);
    }
}
