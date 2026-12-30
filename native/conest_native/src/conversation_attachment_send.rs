use conest_core::conversation_attachment_cancel::Action as Parent;
use conest_core::conversation_attachment_send::{Step, decide};

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_attachment_send_v1(step: u8, parent: u8, flags: u16) -> i32 {
    let step = match step {
        0 => Step::Journal,
        1 => Step::Missing,
        2 => Step::Changed,
        3 => Step::Present,
        4 => Step::Promoted,
        5 => Step::Cancel,
        6 => Step::CancelPreparation,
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
    use super::conest_conversation_attachment_send_v1 as project;

    #[test]
    fn stable_scope_and_stage_ordinals() {
        assert_eq!(project(0, 5, 2119), 5);
        assert_eq!(project(3, 5, 2055), 10);
        assert_eq!(project(4, 5, 2439), 13);
        assert_eq!(project(5, 5, 3079), 16);
        assert_eq!(project(6, 5, 1), 15);
        assert_eq!(project(7, 5, 1), -1);
        assert_eq!(project(6, 6, 1), -1);
        assert_eq!(project(6, 5, 4096), -1);
    }
}
