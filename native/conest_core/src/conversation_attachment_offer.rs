//! Admission of authenticated direct file offers. Descriptor validation,
//! file allocation and all key comparisons remain at their owners.

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Retire,
    Duplicate,
    Confirm,
    Inspect,
    Invalid,
    FreshId,
    SenderId,
    Prepare,
}

const CURRENT: u16 = 1;
const ACTIVE: u16 = 2;
const HELD: u16 = 4;
const OUTBOUND: u16 = 8;
const DELETED: u16 = 16;
const CANCELED: u16 = 32;
const RECIPIENT: u16 = 64;
const SENDER: u16 = 128;
const EXACT: u16 = 256;
const LOCAL: u16 = 512;
const DELIVERED: u16 = 1024;
const RESERVED: u16 = 2048;

/// A completed duplicate may be answered only for the original recipient,
/// sender and exact descriptor. During storage preparation the receiver
/// must still own its own pending row and no transfer may have replaced it.
pub fn project(flags: u16) -> Option<Action> {
    use Action::*;
    if flags >= 4096 {
        return None;
    }
    let matches = flags & (HELD | RECIPIENT | SENDER | EXACT) == HELD | RECIPIENT | SENDER | EXACT
        && flags & (OUTBOUND | DELETED | CANCELED | ACTIVE) == 0;
    Some(if flags & CURRENT == 0 {
        Retire
    } else if flags & RESERVED != 0 {
        if matches && flags & (LOCAL | DELIVERED) == 0 {
            Prepare
        } else {
            Retire
        }
    } else if flags & (HELD | ACTIVE) == 0 {
        Inspect
    } else if matches && flags & (LOCAL | DELIVERED) != 0 {
        Confirm
    } else {
        Duplicate
    })
}

/// Lengths use host UTF-16 units for text and decoded bytes for a poster.
/// Minus one is an omitted optional field. Malformed fields use minus two.
/// A valid but occupied sender ID never replaces any previous message.
pub fn place(caption: i32, album: i32, parent: i32, poster: i32, flags: u8) -> Option<Action> {
    use Action::*;
    const DELETED: u8 = 1;
    const OCCUPIED: u8 = 2;
    if flags >= 4 {
        return None;
    }
    Some(
        if !(0..=4096).contains(&caption)
            || !(-1..=160).contains(&album)
            || !(parent == -1 || (1..=160).contains(&parent))
            || !(-1..=32768).contains(&poster)
        {
            Invalid
        } else if flags & DELETED != 0 {
            Retire
        } else if parent == -1 || flags & OCCUPIED != 0 {
            FreshId
        } else {
            SenderId
        },
    )
}

#[cfg(test)]
mod tests {
    use super::{Action::*, *};

    #[test]
    fn a_completed_reply_never_crosses_row_ownership() {
        let held = CURRENT | HELD | SENDER | RECIPIENT | EXACT;
        assert_eq!(project(CURRENT), Some(Inspect));
        assert_eq!(project(CURRENT | ACTIVE), Some(Duplicate));
        assert_eq!(project(held), Some(Duplicate));
        for completion in [LOCAL, DELIVERED, LOCAL | DELIVERED] {
            assert_eq!(project(held | completion), Some(Confirm));
            for change in [
                HELD, CURRENT, SENDER, RECIPIENT, EXACT, OUTBOUND, DELETED, CANCELED, ACTIVE,
            ] {
                assert_ne!(project((held ^ change) | completion), Some(Confirm));
            }
        }
    }

    #[test]
    fn a_pending_row_must_survive_every_storage_wait() {
        let reserved = CURRENT | HELD | SENDER | RECIPIENT | EXACT | RESERVED;
        for flags in 0..4096 {
            assert_eq!(project(flags) == Some(Prepare), flags == reserved);
        }
    }

    #[test]
    fn metadata_preserves_limits_and_never_resurrects_a_tombstone() {
        assert_eq!(place(0, -1, -1, -1, 0), Some(FreshId));
        assert_eq!(place(4096, 160, 160, 32768, 0), Some(SenderId));
        assert_eq!(place(0, 0, 1, 0, 1), Some(Retire));
        assert_eq!(place(0, 0, 1, 0, 2), Some(FreshId));
        assert_eq!(place(0, 0, 1, 0, 3), Some(Retire));
        for (caption, album, parent, poster) in [
            (-1, 0, 1, 0),
            (4097, 0, 1, 0),
            (0, -2, 1, 0),
            (0, 161, 1, 0),
            (0, 0, 0, 0),
            (0, 0, 161, 0),
            (0, 0, 1, -2),
            (0, 0, 1, 32769),
        ] {
            assert_eq!(place(caption, album, parent, poster, 0), Some(Invalid));
        }
    }
}
