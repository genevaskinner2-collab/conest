//! Project exactly the displayed album members. A tag is not an owner:
//! the selected sender, unique message slot and original file must agree
//! before the first destructive action. Later claims use the same rules.

const TAG: u16 = 1;
const AUTHOR: u16 = 2;
const ORIGINAL: u16 = 4;
const UNIQUE: u16 = 8;
const FILE: u16 = 16;
const OUTBOUND: u16 = 32;
const SENDER: u16 = 64;
const PENDING: u16 = 128;
const IN_FLIGHT: u16 = 256;
const REQUIRED: u16 = TAG | AUTHOR | ORIGINAL | UNIQUE;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
enum Action {
    Skip = 1,
    Local,
    Saved,
    Peer,
    CancelPending,
    CancelActive,
}

/// Seven nine-bit rows fit one signed host integer. Stale or ambiguous
/// selection returns zero, distinct from a valid page of completed files.
/// A separate route identifies local/group rows, Saved Messages or a peer.
pub fn project(route: u8, cancel: u8, rows: u64, count: u8) -> Option<i32> {
    if route > 2 || cancel > 1 || !(1..=7).contains(&count) || rows >> (9 * count) != 0 {
        return None;
    }
    let mut plan = 0;
    for i in 0..count {
        let row = ((rows >> (9 * i)) & 511) as u16;
        if row & REQUIRED != REQUIRED {
            return Some(0);
        }
        let action = if cancel == 0 {
            match route {
                0 => Action::Local,
                1 => Action::Saved,
                _ => Action::Peer,
            }
        } else if route != 2
            || row & (FILE | OUTBOUND | SENDER | IN_FLIGHT) != FILE | OUTBOUND | SENDER | IN_FLIGHT
        {
            Action::Skip
        } else if row & PENDING != 0 {
            Action::CancelPending
        } else {
            Action::CancelActive
        };
        plan |= (action as i32) << (3 * i);
    }
    Some(plan)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stale_or_ambiguous_last_slot_refuses_the_whole_page() {
        let full = i64::MAX as u64;
        for condition in [TAG, AUTHOR, ORIGINAL, UNIQUE] {
            let rows = full ^ (u64::from(condition) << 54);
            assert_eq!(project(2, 0, rows, 7), Some(0));
            assert_eq!(project(2, 1, rows, 7), Some(0));
        }
        for route in 0..=2 {
            let action = i32::from(route) + 2;
            assert_eq!(project(route, 0, full, 7), Some(action * 0o1111111));
        }
    }

    #[test]
    fn state_changes_reselect_cancellation_without_touching_received_files() {
        let pending = u64::from(REQUIRED | FILE | OUTBOUND | SENDER | PENDING | IN_FLIGHT);
        let active = pending ^ u64::from(PENDING);
        let done = active ^ u64::from(IN_FLIGHT);
        let mixed = pending | (done << 9) | (active << 18);
        assert_eq!(project(2, 1, mixed, 3), Some(0o615));
        for route in 0..=1 {
            assert_eq!(project(route, 1, mixed, 3), Some(0o111));
        }
        for condition in [FILE, OUTBOUND, SENDER, IN_FLIGHT] {
            assert_eq!(project(2, 1, pending ^ u64::from(condition), 1), Some(1));
        }
    }
}
