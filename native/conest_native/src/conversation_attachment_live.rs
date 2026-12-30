use conest_core::conversation_attachment_cancel::Action as Parent;
use conest_core::conversation_attachment_live::{Step, decide};

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_attachment_live_v1(step: u8, parent: u8, flags: u16) -> i32 {
    let step = match step {
        0 => Step::Copy,
        1 => Step::Discard,
        2 => Step::Enqueue,
        3 => Step::Retry,
        4 => Step::Offer,
        5 => Step::Accepted,
        6 => Step::Failed,
        _ => return -1,
    };
    let parent = match parent {
        0 => Parent::Missing,
        1 => Parent::Ambiguous,
        2 => Parent::Preserve,
        3 => Parent::Remove,
        4 => Parent::Caption,
        5 => Parent::CancelOutbound,
        _ => return -1,
    };
    decide(step, parent, flags).map_or(-1, |action| action as i32)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_attachment_live_v1 as project;

    #[test]
    fn stable_copy_handoff_and_recovery_codes() {
        assert_eq!(project(0, 5, 519), 1);
        assert_eq!(project(1, 0, 515), 3);
        assert_eq!(project(2, 5, 7), 7);
        assert_eq!(project(4, 5, 31), 8);
        assert_eq!(project(4, 5, 159), 9);
        assert_eq!(project(5, 5, 415), 11);
        assert_eq!(project(6, 5, 31), 12);
        assert_eq!(project(7, 5, 1), -1);
        assert_eq!(project(0, 6, 1), -1);
        assert_eq!(project(0, 0, 1024), -1);
    }
}
