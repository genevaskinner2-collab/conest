/// In place, return one action per receipt (skip, select, rest, defer).
/// Flags are batching support, peer at rest, and collect all eligible rows.
///
/// # Safety
/// The caller lends a writable, aligned array of `count` initialized u16s.
/// The array remains exclusively borrowed only during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_outbox_v1(
    rows: *mut u16,
    count: usize,
    limit: u32,
    flags: u8,
) -> i32 {
    if rows.is_null()
        || !rows.is_aligned()
        || count == 0
        || count > i32::MAX as usize
        || count > isize::MAX as usize / size_of::<u16>()
        || flags > 7
    {
        return -1;
    }
    // SAFETY: null, alignment and byte length checked above. The caller
    // owns the initialized allocation for the duration of this call.
    let rows = unsafe { std::slice::from_raw_parts_mut(rows, count) };
    conest_core::conversation_outbox::select(
        rows,
        limit,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
    )
    .map_or(-1, |n| n as i32)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_outbox_v1 as select;

    #[test]
    fn outbox_rejects_invalid_buffers_and_honors_peer_capability() {
        let mut rows = [2u16, 2, 2];
        let ptr = rows.as_mut_ptr();
        // SAFETY: invalid bounds, flags and pointers are rejected before use.
        unsafe {
            assert_eq!(select(std::ptr::null_mut(), 1, 1, 1), -1);
            assert_eq!(select(ptr, 0, 1, 0), -1);
            assert_eq!(select(ptr, usize::MAX, 1, 1), -1);
            assert_eq!(select(ptr, 3, 0, 1), -1);
            assert_eq!(select(ptr, 3, 1, 8), -1);
            assert_eq!(select(ptr, 3, 3, 0), 1);
        }
        assert_eq!(rows, [1, 0, 0]);
    }
}
