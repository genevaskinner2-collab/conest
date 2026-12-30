/// Convert an anonymous page of duplicate flags into ordered copy spans.
///
/// # Safety
/// The caller lends a writable, aligned array of `3 + count` initialized
/// u64s. No pointer or message identifier survives the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_rewrite_v1(
    buffer: *mut u64,
    count: usize,
    length: usize,
    first: usize,
    prefix: usize,
    cursor: usize,
    unique: u8,
) -> i32 {
    use conest_core::conversation_rewrite::{BATCH, HEADER, Rewrite};
    if buffer.is_null() || !buffer.is_aligned() || count > BATCH || unique > 1 {
        return -1;
    }
    // SAFETY: count and alignment checked above. The fixed header is
    // present even when uniqueness proves there are no flags to read.
    let words = unsafe { std::slice::from_raw_parts_mut(buffer, HEADER + count) };
    Rewrite {
        length,
        first,
        prefix,
        cursor,
        unique: unique != 0,
    }
    .spans(words)
    .map_or(-1, |n| n as i32)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_rewrite_v1 as spans;

    #[test]
    fn bounded_buffer_includes_two_possible_ranges_without_input_flags() {
        let mut data = [0; 3];
        let ptr = data.as_mut_ptr();
        // SAFETY: invalid lengths are rejected before use and the positive
        // probe borrows exactly the initialized three-word array.
        unsafe {
            assert_eq!(spans(std::ptr::null_mut(), 0, 9, 3, 0, 4, 1), -1);
            assert_eq!(spans(ptr, usize::MAX, 9, 3, 0, 4, 0), -1);
            assert_eq!(spans(ptr, 0, 9, 3, 0, 4, 2), -1);
            assert_eq!(spans(ptr, 0, 9, 3, 0, 4, 1), 2);
        }
        assert_eq!(data, [0, 3, (4 << 32) | 5]);
    }
}
