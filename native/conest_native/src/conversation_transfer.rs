use conest_core::conversation_transfer::{project, select};

/// Four phase bits, three progress-source bits, then final badge and
/// candidate flags. Negative values reject unknown tags or fields.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_transfer_v1(session: u8, delivery: u8, flags: u16) -> i32 {
    project(session, delivery, flags).map_or(-1, |result| {
        result.phase as i32
            | (result.progress as i32) << 4
            | i32::from(result.counted) << 7
            | i32::from(result.candidate) << 8
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_transfer_row_v1(flags: u8) -> i32 {
    select(flags).map_or(-1, |row| row as i32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phase_bytes_and_badge_bits_do_not_overlap() {
        let project = conest_conversation_transfer_v1;
        assert_eq!(project(0, 0, 0), 11);
        assert_eq!(project(6, 0, 0), 6 | 32 | 128 | 256);
        assert_eq!(project(6, 4, 0), 8 | 32 | 256);
        assert_eq!(project(6, 0, 1023), 80 | 128 | 256);
        assert_eq!(project(12, 0, 0), -1);
        assert_eq!(conest_conversation_transfer_row_v1(2), 3);
        assert_eq!(conest_conversation_transfer_row_v1(16), -1);
    }
}
