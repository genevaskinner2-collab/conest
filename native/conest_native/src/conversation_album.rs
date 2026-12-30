use conest_core::conversation_album::project;

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_album_v1(route: u8, cancel: u8, rows: u64, count: u8) -> i32 {
    project(route, cancel, rows, count).unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_album_v1 as project;

    #[test]
    fn invalid_lengths_routes_and_unused_bits_never_decide() {
        assert_eq!(project(0, 0, 15, 1), 2);
        assert_eq!(project(1, 0, 15, 1), 3);
        assert_eq!(project(2, 0, 15, 1), 4);
        assert_eq!(project(2, 1, 511, 1), 5);
        assert_eq!(project(2, 1, 383, 1), 6);
        assert_eq!(project(2, 1, 0, 1), 0);
        assert_eq!(project(2, 1, 0, 0), -1);
        assert_eq!(project(2, 1, 0, 8), -1);
        assert_eq!(project(2, 1, 512, 1), -1);
        assert_eq!(project(3, 0, 0, 1), -1);
        assert_eq!(project(1, 2, 0, 1), -1);
    }
}
