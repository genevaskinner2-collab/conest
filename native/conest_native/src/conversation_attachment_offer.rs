use conest_core::conversation_attachment_offer::{place, project};

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_offer_v1(flags: u16) -> i32 {
    project(flags).map_or(-1, |action| action as i32)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_offer_row_v1(
    caption: i32,
    album: i32,
    parent: i32,
    poster: i32,
    flags: u8,
) -> i32 {
    place(caption, album, parent, poster, flags).map_or(-1, |action| action as i32)
}

#[cfg(test)]
mod tests {
    use super::{conest_conversation_offer_row_v1 as row, conest_conversation_offer_v1 as offer};

    #[test]
    fn checked_flags_and_distinct_actions() {
        assert_eq!(offer(0), 0);
        assert_eq!(offer(3), 1);
        assert_eq!(offer(965), 2);
        assert_eq!(offer(1), 3);
        assert_eq!(row(0, 0, 0, 0, 0), 4);
        assert_eq!(row(0, 0, 1, 0, 2), 5);
        assert_eq!(row(0, 0, 1, 0, 0), 6);
        assert_eq!(offer(2501), 7);
        assert_eq!(offer(4096), -1);
        assert_eq!(row(0, 0, 1, 0, 4), -1);
    }
}
