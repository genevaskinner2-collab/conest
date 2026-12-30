//! Project the transfer journal before opening any attachment. Expired
//! journal entries and their parent messages have separate lifetimes.

use crate::conversation_attachment_cancel::Action as Parent;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Keep,
    Drop,
    Migrate,
    Interrupted,
    Original,
    Incoming,
    Outgoing,
    Cancel,
    Fail,
}

fn classify(row: u8) -> Option<Action> {
    use Action::*;
    // TransferState ordinals on the wire, independent of delivery state.
    const PREPARING: u8 = 0;
    const COMPLETED: u8 = 6;
    const CANCELED: u8 = 8;
    const LEGACY: u8 = 16;
    const ORIGINAL: u8 = 32;
    const OUTBOUND: u8 = 64;
    const ROUTABLE: u8 = 128;
    let state = row & 15;
    Some(match state {
        11.. => return None,
        CANCELED => Keep,
        COMPLETED if row & ORIGINAL != 0 => Original,
        _ if state != COMPLETED && row & LEGACY != 0 => Migrate,
        PREPARING => Interrupted,
        _ if row & ROUTABLE == 0 => Drop,
        _ if row & OUTBOUND != 0 => Outgoing,
        _ => Incoming,
    })
}

fn settle(row: u8) -> Option<Action> {
    use Action::*;
    const DUPLICATE_PARENT: u8 = 8;
    const OUTBOUND: u8 = 16;
    const UNIQUE_JOURNAL: u8 = 32;
    const DIRECT: u8 = 64;
    const LEGACY: u8 = 128;
    let parent = row & 7;
    if parent > Parent::CancelOutbound as u8 {
        return None;
    }
    let outgoing = row & OUTBOUND != 0;
    let exact = if outgoing {
        parent == Parent::CancelOutbound as u8
    } else {
        parent == Parent::Remove as u8 || parent == Parent::Caption as u8
    };
    // An ambiguous, completed or redirected file cannot retire someone
    // else's row or authorize immediate removal of a private copy.
    let required = UNIQUE_JOURNAL | DIRECT;
    Some(
        if !exact || row & (required | DUPLICATE_PARENT) != required {
            Drop
        } else if row & LEGACY != 0 {
            Cancel
        } else if outgoing {
            Fail
        } else {
            Drop
        },
    )
}

/// Seven independent bytes per call keep the input positive in Dart.
/// A four-bit action per byte preserves order across the startup walk.
pub fn project(phase: u8, rows: u64, count: u8) -> Option<u32> {
    if !(1..=7).contains(&count) || rows >> (count * 8) != 0 {
        return None;
    }
    let decide = match phase {
        0 => classify,
        1 => settle,
        _ => return None,
    };
    let mut result = 0;
    for i in 0..count {
        let row = (rows >> (8 * i)) as u8;
        result |= (decide(row)? as u32) << (4 * i);
    }
    Some(result)
}

#[cfg(test)]
mod tests {
    use super::{Action::*, *};

    #[test]
    fn terminal_rows_and_interrupted_copies_never_enter_a_live_queue() {
        for flags in (0..=240).step_by(16) {
            assert_eq!(classify(flags | 8), Some(Keep));
            if flags & 32 != 0 {
                assert_eq!(classify(flags | 6), Some(Original));
            }
            assert_eq!(classify(flags | 16), Some(Migrate));
            assert_eq!(classify(flags & !16), Some(Interrupted));
            assert_eq!(classify(flags | 15), None);
        }
        for state in [1, 2, 3, 4, 5, 6, 7, 9, 10] {
            assert_eq!(classify(state), Some(Drop));
            assert_eq!(classify(state | 128), Some(Incoming));
            assert_eq!(classify(state | 192), Some(Outgoing));
            if state != 6 {
                assert_eq!(classify(state | 16), Some(Migrate));
            }
        }
    }

    #[test]
    fn a_missing_or_shared_claim_only_retires_the_journal_entry() {
        let send = 16 | 32 | 64 | Parent::CancelOutbound as u8;
        assert_eq!(settle(send), Some(Fail));
        for direction in [
            send,
            32 | 64 | Parent::Remove as u8,
            32 | 64 | Parent::Caption as u8,
        ] {
            assert_eq!(settle(direction | 128), Some(Cancel));
            if direction != send {
                assert_eq!(settle(direction), Some(Drop));
            }
            for entry in [direction, direction | 128] {
                for bit in [8, 16, 32, 64] {
                    assert_eq!(settle(entry ^ bit), Some(Drop));
                }
                for other in [Parent::Missing, Parent::Ambiguous, Parent::Preserve] {
                    assert_eq!(settle(entry & !7 | other as u8), Some(Drop));
                }
            }
        }
    }
}
