use conest_core::conversation_attachment_cancel::Action as Parent;
use conest_core::conversation_attachment_manual::{Step, decide};

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_attachment_manual_v1(step: u8, parent: u8, flags: u8) -> i32 {
    let step = match step {
        0 => Step::Approve,
        1 => Step::Reject,
        2 => Step::Prepared,
        3 => Step::Saved,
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
    decide(step, parent, flags) as i32
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_attachment_manual_v1 as project;

    #[test]
    fn stage_and_parent_ordinals_are_checked() {
        assert_eq!(project(0, 3, 7), 1);
        assert_eq!(project(1, 0, 7), 7);
        assert_eq!(project(1, 0, 15), 9);
        assert_eq!(project(2, 4, 103), 5);
        assert_eq!(project(3, 4, 229), 6);
        assert_eq!(project(4, 3, 7), -1);
        assert_eq!(project(1, 6, 7), -1);
    }
}
