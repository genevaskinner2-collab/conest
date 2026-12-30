use conest_core::conversation_attachment_cancel::resolve;

/// Low three bits are the action, remaining bits the index within the page.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_attachment_cancel_v1(scope: u8, rows: u64, count: u8) -> i32 {
    resolve(scope, rows, count).map_or(-1, |(action, slot)| action as i32 | (i32::from(slot) << 3))
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_attachment_cancel_v1 as project;

    #[test]
    fn stable_scope_action_and_page_bounds() {
        assert_eq!(project(0, 7, 1), 3);
        assert_eq!(project(1, 15, 1), 5);
        assert_eq!(project(2, 7, 1), 1);
        assert_eq!(project(0, 39 << 48, 7), 52);
        assert_eq!(project(0, 0, 0), -1);
        assert_eq!(project(0, 0, 8), -1);
        assert_eq!(project(0, 256, 1), -1);
        assert_eq!(project(4, 0, 1), -1);
    }
}
