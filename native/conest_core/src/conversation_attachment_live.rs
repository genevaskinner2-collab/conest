//! A live file is owned by both its journal entry and its message. A
//! caption can change during a long copy or while a route is waiting.

use crate::conversation_attachment_cancel::Action as Parent;

const LIVE: u16 = 1;
const SESSION: u16 = 2;
const RECIPIENT: u16 = 4;
const ACCEPTED: u16 = 8;
const ACTIVE: u16 = 16;
const PAUSED: u16 = 32;
const DUPLICATE: u16 = 64;
const CHANGED: u16 = 128;
const EDITED: u16 = 256;
const PREPARING: u16 = 512;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Step {
    Copy,
    Discard,
    Enqueue,
    Retry,
    Offer,
    Accepted,
    Failed,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Stop,
    Prepare,
    DropRow,
    DropJournal,
    Detach,
    Release,
    Retire,
    Queue,
    Send,
    Rebuild,
    Confirm,
    Correct,
    Backoff,
}

pub fn decide(step: Step, parent: Parent, flags: u16) -> Option<Action> {
    use Action::*;
    if flags & !1023 != 0 {
        return None;
    }
    if flags & LIVE == 0 {
        return Some(Stop);
    }
    let exact = parent == Parent::CancelOutbound && flags & DUPLICATE == 0;
    let contact = flags & RECIPIENT != 0;
    if matches!(step, Step::Copy | Step::Discard) {
        return Some(if flags & (SESSION | PREPARING) != SESSION | PREPARING {
            Stop
        } else if step == Step::Discard {
            if exact { DropRow } else { DropJournal }
        } else if exact && contact {
            Prepare
        } else {
            Stop
        });
    }
    if flags & (SESSION | PREPARING) != SESSION {
        return Some(Detach);
    }
    if !exact {
        return Some(Release);
    }
    if !contact {
        return Some(Retire);
    }
    if flags & PAUSED != 0 {
        return Some(Stop);
    }
    if matches!(step, Step::Enqueue | Step::Retry) {
        // A pending relationship can own a local queue, never a handoff.
        return Some(Queue);
    }
    if flags & (ACCEPTED | ACTIVE) != ACCEPTED | ACTIVE {
        return Some(Stop);
    }
    let changed = flags & CHANGED != 0;
    Some(match step {
        // A transport already took the original. A second offer would be
        // deduplicated and could not communicate the new caption.
        Step::Accepted if changed && flags & EDITED != 0 => Correct,
        Step::Accepted => Confirm,
        Step::Offer | Step::Failed if changed => Rebuild,
        Step::Offer => Send,
        Step::Failed => Backoff,
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::{Action::*, *};

    const CURRENT: Parent = Parent::CancelOutbound;
    const READY: u16 = LIVE | SESSION | RECIPIENT | ACCEPTED | ACTIVE;

    #[test]
    fn a_late_worker_cannot_remove_a_replacement() {
        let held = LIVE | SESSION | PREPARING;
        assert_eq!(decide(Step::Copy, CURRENT, held | RECIPIENT), Some(Prepare));
        assert_eq!(decide(Step::Copy, CURRENT, held), Some(Stop));
        assert_eq!(decide(Step::Discard, CURRENT, held), Some(DropRow));
        assert_eq!(
            decide(Step::Discard, CURRENT, held | DUPLICATE),
            Some(DropJournal)
        );
        assert_eq!(
            decide(Step::Discard, Parent::Missing, held),
            Some(DropJournal)
        );
        for missing in [LIVE, SESSION, PREPARING] {
            assert_eq!(decide(Step::Discard, CURRENT, held ^ missing), Some(Stop));
        }
    }

    #[test]
    fn stale_sends_cannot_claim_a_different_journal_or_message() {
        for step in [
            Step::Enqueue,
            Step::Retry,
            Step::Offer,
            Step::Accepted,
            Step::Failed,
        ] {
            assert_eq!(decide(step, CURRENT, READY ^ LIVE), Some(Stop));
            assert_eq!(decide(step, CURRENT, READY ^ SESSION), Some(Detach));
            assert_eq!(decide(step, CURRENT, READY | PREPARING), Some(Detach));
            assert_eq!(decide(step, CURRENT, READY | DUPLICATE), Some(Release));
            assert_eq!(decide(step, Parent::Preserve, READY), Some(Release));
            assert_eq!(decide(step, CURRENT, READY ^ RECIPIENT), Some(Retire));
            assert_eq!(decide(step, CURRENT, READY | PAUSED), Some(Stop));
        }
    }

    #[test]
    fn only_a_current_active_route_can_send_or_acknowledge() {
        for step in [Step::Enqueue, Step::Retry] {
            assert_eq!(
                decide(step, CURRENT, READY ^ ACCEPTED ^ ACTIVE),
                Some(Queue)
            );
        }
        for step in [Step::Offer, Step::Accepted, Step::Failed] {
            for missing in [ACTIVE, ACCEPTED] {
                assert_eq!(decide(step, CURRENT, READY ^ missing), Some(Stop));
            }
        }
        assert_eq!(decide(Step::Offer, CURRENT, READY), Some(Send));
        assert_eq!(decide(Step::Failed, CURRENT, READY), Some(Backoff));
        for step in [Step::Offer, Step::Failed] {
            assert_eq!(decide(step, CURRENT, READY | CHANGED), Some(Rebuild));
        }
        assert_eq!(decide(Step::Accepted, CURRENT, READY), Some(Confirm));
        assert_eq!(
            decide(Step::Accepted, CURRENT, READY | CHANGED | EDITED),
            Some(Correct)
        );
    }
}
