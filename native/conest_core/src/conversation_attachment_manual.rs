//! A manual decision belongs to a waiting inbound session. Approval is
//! revisited after allocating storage and after making its path durable.
//! A decline can retire a stale offer without deleting a replacement row.

use crate::conversation_attachment_cancel::Action as Parent;

const LIVE: u8 = 1;
const WAITING: u8 = 2;
const AUTHORIZED: u8 = 4;
const OWN: u8 = 8;
const DUPLICATE: u8 = 16;
const PARTIAL: u8 = 32;
const LARGE: u8 = 64;
const DIRECT: u8 = 128;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Step {
    Approve,
    Reject,
    Prepared,
    Saved,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Action {
    Stop,
    Allocate,
    Resume,
    WaitForStorage,
    Save,
    SaveForDirect,
    Request,
    Forget,
    Decline,
    DeclineOwn,
}

pub fn decide(step: Step, parent: Parent, flags: u8) -> Action {
    use Action::*;
    if flags & LIVE == 0 || (flags & WAITING != 0) == (step == Step::Saved) {
        return Stop;
    }
    let own = flags & OWN != 0;
    let authorized =
        flags & AUTHORIZED != 0 && (own || matches!(parent, Parent::Remove | Parent::Caption));
    if step == Step::Reject {
        return if !authorized {
            Forget
        } else if own {
            DeclineOwn
        } else {
            Decline
        };
    }
    // Completion still publishes a delivery receipt by message ID. A
    // targeted decline is safe for a mixed legacy ID, a download is not.
    if !authorized || flags & DUPLICATE != 0 {
        return Stop;
    }
    let partial = flags & PARTIAL != 0;
    let route = flags & LARGE == 0 || flags & DIRECT != 0;
    match step {
        Step::Approve if partial => Resume,
        Step::Approve => Allocate,
        Step::Prepared if !partial => WaitForStorage,
        Step::Prepared if !route => SaveForDirect,
        Step::Prepared => Save,
        Step::Saved if partial && route => Request,
        _ => Stop,
    }
}

#[cfg(test)]
mod tests {
    use super::{Action::*, Step::*, *};

    const OFFER: u8 = LIVE | WAITING | AUTHORIZED;

    #[test]
    fn a_stale_parent_can_only_be_forgotten() {
        for parent in [
            Parent::Missing,
            Parent::Ambiguous,
            Parent::Preserve,
            Parent::CancelOutbound,
        ] {
            assert_eq!(decide(Approve, parent, OFFER), Stop);
            assert_eq!(decide(Prepared, parent, OFFER | PARTIAL), Stop);
            assert_eq!(decide(Saved, parent, LIVE | PARTIAL | AUTHORIZED), Stop);
            assert_eq!(decide(Reject, parent, OFFER), Forget);
        }
        assert_eq!(decide(Approve, Parent::Remove, OFFER | DUPLICATE), Stop);
        assert_eq!(decide(Reject, Parent::Remove, OFFER | DUPLICATE), Decline);
        assert_eq!(decide(Reject, Parent::Caption, OFFER & !AUTHORIZED), Forget);
        assert_eq!(decide(Reject, Parent::Caption, OFFER & !LIVE), Stop);
        assert_eq!(decide(Reject, Parent::Caption, OFFER & !WAITING), Stop);
    }

    #[test]
    fn own_device_service_never_deletes_the_original() {
        assert_eq!(decide(Approve, Parent::Missing, OFFER | OWN), Allocate);
        assert_eq!(decide(Reject, Parent::Missing, OFFER | OWN), DeclineOwn);
        assert_eq!(decide(Reject, Parent::Caption, OFFER | OWN), DeclineOwn);
        assert_eq!(
            decide(Approve, Parent::Missing, (OFFER | OWN) & !AUTHORIZED),
            Stop
        );
    }

    #[test]
    fn storage_and_route_are_rechecked_before_requests() {
        for parent in [Parent::Remove, Parent::Caption] {
            assert_eq!(decide(Approve, parent, OFFER), Allocate);
            assert_eq!(decide(Approve, parent, OFFER | PARTIAL), Resume);
            assert_eq!(decide(Prepared, parent, OFFER), WaitForStorage);
            assert_eq!(decide(Prepared, parent, OFFER | PARTIAL), Save);
            assert_eq!(
                decide(Prepared, parent, OFFER | PARTIAL | LARGE),
                SaveForDirect
            );
            assert_eq!(
                decide(Prepared, parent, OFFER | PARTIAL | LARGE | DIRECT),
                Save
            );
            let saved = (OFFER | PARTIAL) & !WAITING;
            assert_eq!(decide(Saved, parent, saved), Request);
            for lost in [LIVE, AUTHORIZED, PARTIAL] {
                assert_eq!(decide(Saved, parent, saved & !lost), Stop);
            }
            assert_eq!(decide(Saved, parent, saved | WAITING), Stop);
            assert_eq!(decide(Saved, parent, saved | LARGE), Stop);
            assert_eq!(decide(Saved, parent, saved | LARGE | DIRECT), Request);
        }
    }
}
