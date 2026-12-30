//! Project a pending send both before and after the platform checks its
//! source. A surviving spool alone cannot authorize an offer or a receipt.

use crate::conversation_attachment_cancel::Action as Parent;

const LIVE: u16 = 1;
const SOURCE: u16 = 2;
const RECIPIENT: u16 = 4;
const DUPLICATE: u16 = 8;
const LINKED: u16 = 16;
const COMPLETED: u16 = 32;
const LEGACY: u16 = 64;
const PAUSED: u16 = 128;
const FAILED: u16 = 256;
const RELAY: u16 = 512;
const SEND: u16 = 1024;
const COMPOSE: u16 = 2048;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Step {
    Journal,
    Missing,
    Changed,
    Present,
    Promoted,
    Cancel,
    CancelPreparation,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Stop,
    Keep,
    Hold,
    Linked,
    Retire,
    Pin,
    Inspect,
    Missing,
    RecoverRelay,
    Changed,
    Queue,
    Pause,
    Reconnect,
    RestorePause,
    CancelLocal,
    CancelQuiet,
    CancelPeer,
}

pub fn decide(step: Step, parent: Parent, flags: u16) -> Option<Action> {
    use Action::*;
    if flags & !4095 != 0 {
        return None;
    }
    if flags & LIVE == 0 {
        return Some(Stop);
    }
    let exact = parent == Parent::CancelOutbound && flags & (DUPLICATE | LINKED) == 0;
    let source = flags & SOURCE != 0;
    let recipient = flags & RECIPIENT != 0;
    if matches!(step, Step::Cancel | Step::CancelPreparation) {
        // A provisional session has no file yet. Its original message can
        // still be canceled without sending an offer or a withdrawal.
        return Some(
            if !exact || flags & COMPLETED != 0 || (!source && step == Step::Cancel) {
                CancelLocal
            } else if step == Step::CancelPreparation || !recipient || flags & SEND == 0 {
                CancelQuiet
            } else {
                CancelPeer
            },
        );
    }
    if flags & COMPLETED != 0 {
        return Some(Keep);
    }
    if flags & LINKED != 0 {
        return Some(Linked);
    }
    if !exact || !source {
        return Some(Hold);
    }
    if !recipient {
        return Some(Retire);
    }
    if flags & COMPOSE == 0 {
        return Some(Hold);
    }
    let paused = flags & PAUSED != 0;
    Some(match step {
        Step::Journal if flags & LEGACY != 0 => Pin,
        Step::Journal => Inspect,
        Step::Missing if flags & RELAY != 0 => RecoverRelay,
        Step::Missing => Missing,
        Step::Changed => Changed,
        Step::Promoted if flags & FAILED != 0 => {
            if paused {
                RestorePause
            } else {
                Reconnect
            }
        }
        Step::Present | Step::Promoted => {
            if paused {
                Pause
            } else {
                Queue
            }
        }
        Step::Cancel | Step::CancelPreparation => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::{Action::*, *};

    const VALID: u16 = LIVE | SOURCE | RECIPIENT | COMPOSE | SEND;
    const EXACT: Parent = Parent::CancelOutbound;

    #[test]
    fn no_source_observation_overrides_ownership() {
        for step in [
            Step::Journal,
            Step::Missing,
            Step::Changed,
            Step::Present,
            Step::Promoted,
        ] {
            for parent in [
                Parent::Missing,
                Parent::Ambiguous,
                Parent::Preserve,
                Parent::Remove,
                Parent::Caption,
            ] {
                assert_eq!(decide(step, parent, VALID), Some(Hold));
            }
            assert_eq!(decide(step, EXACT, VALID | DUPLICATE), Some(Hold));
            assert_eq!(decide(step, EXACT, VALID & !SOURCE), Some(Hold));
            assert_eq!(decide(step, EXACT, VALID & !RECIPIENT), Some(Retire));
            assert_eq!(decide(step, EXACT, VALID & !COMPOSE), Some(Hold));
            assert_eq!(decide(step, EXACT, VALID | LINKED), Some(Linked));
            assert_eq!(decide(step, EXACT, VALID | COMPLETED), Some(Keep));
            assert_eq!(decide(step, EXACT, VALID & !LIVE), Some(Stop));
        }
    }

    #[test]
    fn only_a_verified_source_can_restore_the_queue() {
        assert_eq!(decide(Step::Journal, EXACT, VALID | LEGACY), Some(Pin));
        assert_eq!(decide(Step::Journal, EXACT, VALID), Some(Inspect));
        assert_eq!(decide(Step::Missing, EXACT, VALID), Some(Missing));
        assert_eq!(
            decide(Step::Missing, EXACT, VALID | RELAY),
            Some(RecoverRelay)
        );
        assert_eq!(decide(Step::Changed, EXACT, VALID), Some(Changed));
        for step in [Step::Present, Step::Promoted] {
            assert_eq!(decide(step, EXACT, VALID), Some(Queue));
            assert_eq!(decide(step, EXACT, VALID | PAUSED), Some(Pause));
        }
        assert_eq!(
            decide(Step::Promoted, EXACT, VALID | FAILED),
            Some(Reconnect)
        );
        assert_eq!(
            decide(Step::Promoted, EXACT, VALID | PAUSED | FAILED),
            Some(RestorePause)
        );
    }

    #[test]
    fn contact_and_message_replacement_have_different_effects() {
        assert_eq!(decide(Step::Cancel, EXACT, VALID), Some(CancelPeer));
        assert_eq!(
            decide(Step::Cancel, EXACT, VALID & !RECIPIENT),
            Some(CancelQuiet)
        );
        assert_eq!(
            decide(Step::Cancel, EXACT, VALID & !SEND),
            Some(CancelQuiet)
        );
        assert_eq!(
            decide(Step::Cancel, EXACT, VALID & !SOURCE),
            Some(CancelLocal)
        );
        assert_eq!(
            decide(Step::CancelPreparation, EXACT, LIVE),
            Some(CancelQuiet)
        );
        for step in [Step::Cancel, Step::CancelPreparation] {
            assert_eq!(decide(step, EXACT, VALID | DUPLICATE), Some(CancelLocal));
            assert_eq!(decide(step, Parent::Preserve, VALID), Some(CancelLocal));
            assert_eq!(decide(step, EXACT, VALID | COMPLETED), Some(CancelLocal));
            assert_eq!(decide(step, EXACT, VALID & !LIVE), Some(Stop));
        }
    }
}
