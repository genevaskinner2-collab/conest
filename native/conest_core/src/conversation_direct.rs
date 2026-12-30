//! Project an authenticated direct copy against the live chat. Each yield
//! invalidates the previous decision: a linked device can insert, edit or
//! remove the same ID while the receiver is preparing its preview.

const CURRENT: u8 = 1;
const SENDER: u8 = 2;
const DELETED: u8 = 4;
const KNOWN: u8 = 8;
const CONFLICT: u8 = 16;
const PREVIEW: u8 = 32;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Discard,
    Retry,
    Preview,
    Append,
    Acknowledge,
    Notify,
    Record,
}

/// Stages are decoded, previewed, published and acknowledged. After a
/// successful write even a same-owner reload can lose the published row.
/// Leave the lease available until the row is held again.
pub fn project(stage: u8, flags: u8) -> Option<Action> {
    use Action::*;
    if stage > 3 || flags >= 64 {
        return None;
    }
    let action = if flags & CURRENT == 0 {
        Retry
    } else if flags & (DELETED | CONFLICT) != 0 {
        Discard
    } else if flags & SENDER == 0 {
        // A sender retired during preview originally held a valid lease.
        // Never answer them from the replacement contact.
        if stage == 1 { Retry } else { Discard }
    } else if flags & KNOWN != 0 {
        match stage {
            0 | 1 => Acknowledge,
            2 => Notify,
            _ => Record,
        }
    } else if stage >= 2 {
        Retry
    } else if stage == 0 && flags & PREVIEW != 0 {
        Preview
    } else {
        Append
    };
    Some(action)
}

#[cfg(test)]
mod tests {
    use super::{Action::*, *};

    #[test]
    fn a_preview_never_replaces_a_linked_copy() {
        let current = CURRENT | SENDER;
        assert_eq!(project(0, current), Some(Append));
        assert_eq!(project(0, current | PREVIEW), Some(Preview));
        assert_eq!(project(1, current | PREVIEW), Some(Append));
        for stage in [0, 1] {
            assert_eq!(project(stage, current | PREVIEW | KNOWN), Some(Acknowledge));
        }
        assert_eq!(project(2, current | KNOWN), Some(Notify));
        assert_eq!(project(3, current | KNOWN), Some(Record));
        for stage in [2, 3] {
            assert_eq!(project(stage, current), Some(Retry));
        }
    }

    #[test]
    fn conflicts_tombstones_and_retired_profiles_never_publish() {
        for stage in 0..4 {
            for flags in 0..64 {
                let action = project(stage, flags).unwrap();
                if flags & CURRENT == 0 {
                    assert_eq!(action, Retry);
                } else if flags & (CONFLICT | DELETED) != 0 {
                    assert_eq!(action, Discard);
                } else if flags & SENDER == 0 {
                    assert_eq!(action, if stage == 1 { Retry } else { Discard });
                }
            }
        }
    }
}
