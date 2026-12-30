//! Resume only the owner's regular partial. The completed bitmap has its
//! own verification path and must never reenter block acquisition.

use crate::conversation_attachment_cancel::Action as Parent;

const LIVE: u8 = 1;
const AUTHORIZED: u8 = 2;
const OWN: u8 = 4;
const DUPLICATE: u8 = 8;
const PAUSED: u8 = 16;
const WAITING: u8 = 32;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Observation {
    NoPartial,
    Unbound,
    Canonical,
    Missing,
    WrongLength,
    Ready,
    FinalBitmap,
    InvalidBitmap,
    Cancel,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Stop,
    Prompt,
    Inspect,
    Reset,
    RetireInvalid,
    Hold,
    Resume,
    Pause,
    Verify,
    Restart,
    CancelLocal,
    CancelOwn,
    CancelDirect,
}

pub fn decide(observation: Observation, parent: Parent, flags: u8) -> Option<Action> {
    use Action::*;
    use Observation::*;
    if flags & !63 != 0 {
        return None;
    }
    if flags & LIVE == 0 {
        return Some(Stop);
    }
    let own = flags & OWN != 0;
    let matches =
        flags & AUTHORIZED != 0 && (own || matches!(parent, Parent::Remove | Parent::Caption));
    Some(match observation {
        Cancel if !matches => CancelLocal,
        Cancel if own => CancelOwn,
        Cancel => CancelDirect,
        // Verification performs its own exact row and account checks.
        FinalBitmap => Verify,
        InvalidBitmap => Restart,
        NoPartial => Prompt,
        Unbound => Reset,
        // Keep the journal intact for stale or ambiguous records. Do not
        // inspect or erase bytes now belonging to another row.
        _ if !matches || flags & DUPLICATE != 0 => Hold,
        Canonical => Inspect,
        Missing => Reset,
        WrongLength => RetireInvalid,
        Ready if flags & WAITING != 0 => Hold,
        Ready if flags & PAUSED != 0 => Pause,
        Ready => Resume,
    })
}

#[cfg(test)]
mod tests {
    use super::{Action::*, Observation::*, *};

    const OFFER: u8 = LIVE | AUTHORIZED;

    #[test]
    fn the_source_is_bound_before_inspection_and_after_stat() {
        for parent in [
            Parent::Missing,
            Parent::Ambiguous,
            Parent::Preserve,
            Parent::CancelOutbound,
        ] {
            for seen in [Canonical, Missing, WrongLength, Ready] {
                assert_eq!(decide(seen, parent, OFFER), Some(Hold));
            }
            assert_eq!(decide(Cancel, parent, OFFER), Some(CancelLocal));
        }
        for seen in [Canonical, WrongLength, Ready] {
            assert_eq!(decide(seen, Parent::Remove, LIVE), Some(Hold));
            assert_eq!(decide(seen, Parent::Caption, OFFER | DUPLICATE), Some(Hold));
            assert_eq!(decide(seen, Parent::Caption, 0), Some(Stop));
        }
        assert_eq!(decide(Unbound, Parent::Remove, OFFER), Some(Reset));
        assert_eq!(decide(Canonical, Parent::Remove, OFFER), Some(Inspect));
        assert_eq!(
            decide(WrongLength, Parent::Caption, OFFER),
            Some(RetireInvalid)
        );
        assert_eq!(decide(Missing, Parent::Caption, OFFER), Some(Reset));
    }

    #[test]
    fn a_completed_or_waiting_record_never_asks_for_more_blocks() {
        for flags in 0..=63 {
            if flags & LIVE == 0 {
                continue;
            }
            assert_eq!(decide(FinalBitmap, Parent::Caption, flags), Some(Verify));
            assert_eq!(decide(InvalidBitmap, Parent::Remove, flags), Some(Restart));
            assert_eq!(decide(NoPartial, Parent::Missing, flags), Some(Prompt));
        }
        assert_eq!(decide(Ready, Parent::Remove, OFFER | WAITING), Some(Hold));
        assert_eq!(decide(Ready, Parent::Caption, OFFER | PAUSED), Some(Pause));
        assert_eq!(decide(Ready, Parent::Caption, OFFER), Some(Resume));
        assert_eq!(decide(Ready, Parent::Missing, OFFER | OWN), Some(Resume));
    }

    #[test]
    fn cancellation_of_a_copy_cannot_change_its_source_message() {
        assert_eq!(
            decide(Cancel, Parent::Missing, OFFER | OWN),
            Some(CancelOwn)
        );
        assert_eq!(
            decide(Cancel, Parent::Remove, LIVE | OWN),
            Some(CancelLocal)
        );
        assert_eq!(
            decide(Cancel, Parent::Caption, OFFER | DUPLICATE),
            Some(CancelDirect)
        );
        assert_eq!(decide(Cancel, Parent::Remove, 0), Some(Stop));
    }
}
