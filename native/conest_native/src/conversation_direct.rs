use conest_core::conversation_direct::project;

/// No contact, message or profile identifiers cross this boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_direct_v1(stage: u8, flags: u8) -> i32 {
    project(stage, flags).map_or(-1, |action| action as i32)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_direct_v1 as project;

    #[test]
    fn direct_projection_tags_are_stable_and_checked() {
        assert_eq!(project(0, 0), 1);
        assert_eq!(project(0, 35), 2);
        assert_eq!(project(1, 3), 3);
        assert_eq!(project(1, 11), 4);
        assert_eq!(project(2, 11), 5);
        assert_eq!(project(3, 11), 6);
        assert_eq!(project(3, 27), 0);
        assert_eq!(project(4, 3), -1);
        assert_eq!(project(0, 64), -1);
    }
}
