use conest_core::conversation_attachment_journal::project;

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_attachment_journal_v1(
    phase: u8,
    rows: u64,
    count: u8,
) -> i32 {
    project(phase, rows, count).map_or(-1, |actions| actions as i32)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_attachment_journal_v1 as project;

    #[test]
    fn malformed_fields_and_invalid_pages_are_rejected() {
        assert_eq!(project(0, 0xc2812600110208, 7), 0x6543210);
        assert_eq!(project(1, 0x75f5, 2), 0x87);
        assert_eq!(project(1, 0x75fd, 2), 0x81);
        assert_eq!(project(0, 11, 1), -1);
        assert_eq!(project(1, 6, 1), -1);
        assert_eq!(project(2, 0, 1), -1);
        assert_eq!(project(0, 0, 0), -1);
        assert_eq!(project(0, 0, 8), -1);
        assert_eq!(project(0, 256, 1), -1);
    }
}
