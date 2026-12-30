/// The first three words retain the current imported and unread boundaries
/// and the projected mark. Each page contains at most 512 timestamps.
///
/// # Safety
/// The caller lends a writable, aligned array of `3 + count` initialized
/// i64s. No reference is retained beyond this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_import_v1(
    buffer: *mut i64,
    count: usize,
    read: i64,
    flags: u8,
) -> i32 {
    use conest_core::conversation_import::{BATCH, HEADER, advance};
    if buffer.is_null() || !buffer.is_aligned() || !(1..=BATCH).contains(&count) || flags > 2 {
        return -1;
    }
    // SAFETY: count and alignment checked above. The caller owns the
    // initialized state and payload in one allocation.
    let words = unsafe { std::slice::from_raw_parts_mut(buffer, HEADER + count) };
    advance(words, read, flags == 1, flags == 2).unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_import_v1 as project;

    #[test]
    fn bounds_and_flags_precede_access() {
        let mut words = [i64::MIN, 12, i64::MIN, 13];
        let ptr = words.as_mut_ptr();
        // SAFETY: positive inputs borrow exactly four initialized words.
        unsafe {
            assert_eq!(project(std::ptr::null_mut(), 1, 0, 0), -1);
            assert_eq!(project(ptr, usize::MAX, 0, 0), -1);
            assert_eq!(project(ptr, 0, 0, 0), -1);
            assert_eq!(project(ptr, 1, 0, 3), -1);
            assert_eq!(project(ptr, 1, 0, 2), 2049);
        }
        assert_eq!(words, [13, 12, 11, 13]);
    }
}
