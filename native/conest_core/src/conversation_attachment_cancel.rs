//! Resolve a canceled transfer against the live direct history. A restored
//! message ID can also occur on unrelated rows. Only the exact file and
//! original sender/recipient pair may authorize a parent change.

const FILE: u8 = 1;
const AUTHOR: u8 = 2;
const RECIPIENT: u8 = 4;
const OUTBOUND: u8 = 8;
const DELETED: u8 = 16;
const CAPTION: u8 = 32;
const SETTLED: u8 = 64;
const CANCELED: u8 = 128;
const REQUIRED: u8 = FILE | AUTHOR | RECIPIENT;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Missing,
    Ambiguous,
    Preserve,
    Remove,
    Caption,
    CancelOutbound,
}

/// Up to seven candidate rows packed in chronological-independent history
/// order. Bit zero denotes sending, bit one an earlier page's exact match.
pub fn resolve(scope: u8, rows: u64, count: u8) -> Option<(Action, u8)> {
    if scope > 3 || !(1..=7).contains(&count) || rows >> (count * 8) != 0 {
        return None;
    }
    let sending = scope & 1 != 0;
    let mut matched = scope & 2 != 0;
    let mut chosen = (Action::Missing, 0);
    for i in 0..count {
        let row = (rows >> (i * 8)) as u8;
        if row & REQUIRED != REQUIRED || (row & OUTBOUND != 0) != sending {
            continue;
        }
        if matched {
            return Some((Action::Ambiguous, 0));
        }
        matched = true;
        let action = if row & (DELETED | SETTLED | CANCELED) != 0 {
            Action::Preserve
        } else if sending {
            Action::CancelOutbound
        } else if row & CAPTION != 0 {
            Action::Caption
        } else {
            Action::Remove
        };
        chosen = (action, i);
    }
    Some(chosen)
}

#[cfg(test)]
mod tests {
    use super::{Action::*, *};

    #[test]
    fn only_a_unique_original_authorizes_mutation() {
        let target = u64::from(REQUIRED | CAPTION);
        for field in [FILE, AUTHOR, RECIPIENT, OUTBOUND] {
            let unrelated = target ^ u64::from(field);
            assert_eq!(resolve(0, unrelated, 1), Some((Missing, 0)));
            assert_eq!(
                resolve(0, unrelated | (target << 48), 7),
                Some((Caption, 6))
            );
        }
        assert_eq!(resolve(0, target | (target << 16), 3), Some((Ambiguous, 0)));
        assert_eq!(resolve(2, target, 1), Some((Ambiguous, 0)));
        assert_eq!(resolve(2, 0, 1), Some((Missing, 0)));
    }

    #[test]
    fn settled_or_removed_files_are_never_downgraded() {
        for (scope, row, action) in [
            (0, REQUIRED, Remove),
            (0, REQUIRED | CAPTION, Caption),
            (1, REQUIRED | OUTBOUND | CAPTION, CancelOutbound),
        ] {
            assert_eq!(resolve(scope, row.into(), 1), Some((action, 0)));
            for terminal in [DELETED, SETTLED, CANCELED] {
                assert_eq!(
                    resolve(scope, (row | terminal).into(), 1),
                    Some((Preserve, 0))
                );
            }
        }
    }
}
