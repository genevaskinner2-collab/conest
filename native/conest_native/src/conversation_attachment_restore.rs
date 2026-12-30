use conest_core::conversation_attachment_cancel::Action as Parent;
use conest_core::conversation_attachment_restore::{Observation, decide};

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_attachment_restore_v1(
    observation: u8,
    parent: u8,
    flags: u8,
) -> i32 {
    let observation = match observation {
        0 => Observation::NoPartial,
        1 => Observation::Unbound,
        2 => Observation::Canonical,
        3 => Observation::Missing,
        4 => Observation::WrongLength,
        5 => Observation::Ready,
        6 => Observation::FinalBitmap,
        7 => Observation::InvalidBitmap,
        8 => Observation::Cancel,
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
    decide(observation, parent, flags).map_or(-1, |action| action as i32)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_attachment_restore_v1 as project;

    #[test]
    fn observation_parent_and_scope_abi_are_stable() {
        assert_eq!(project(2, 3, 3), 2);
        assert_eq!(project(4, 1, 3), 5);
        assert_eq!(project(5, 4, 3), 6);
        assert_eq!(project(8, 3, 3), 12);
        assert_eq!(project(9, 3, 3), -1);
        assert_eq!(project(5, 6, 3), -1);
        assert_eq!(project(5, 3, 64), -1);
    }
}
