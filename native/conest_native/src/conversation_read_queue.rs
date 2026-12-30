/// Reconcile a chunk of pending receipts against the same sender table.
/// Flags denote group, continuation, and more pending rows. Negative
/// results invalidate the entire provisional plan, including prior chunks.
///
/// # Safety
/// The caller lends a writable, aligned array of initialized words covering
/// `targets + count` u32s. The same sender table must survive each chunk.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_read_queue_v1(
    buffer: *mut u32,
    targets: usize,
    count: usize,
    flags: u8,
) -> i32 {
    use conest_core::conversation_read_queue::{BATCH, MAX_TARGETS, reconcile};
    if buffer.is_null()
        || !buffer.is_aligned()
        || !(1..=MAX_TARGETS).contains(&targets)
        || count > BATCH
        || targets + count > isize::MAX as usize / size_of::<u32>()
        || flags > 7
    {
        return -1;
    }
    // SAFETY: null, alignment and byte length checked above. Splitting
    // the caller's initialized allocation gives two disjoint views.
    let words = unsafe { std::slice::from_raw_parts_mut(buffer, targets + count) };
    let (senders, pending) = words.split_at_mut(targets);
    reconcile(
        senders,
        pending,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
    )
    .map_or(-1, |n| n as i32)
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_read_queue_v1 as plan;

    #[test]
    fn invalid_buffers_are_rejected_before_borrow() {
        let mut data = [11, 13, 9, 1, 5, 6, 11];
        let ptr = data.as_mut_ptr();
        // SAFETY: negative probes are rejected before use. The live
        // allocation covers every element in the positive probe.
        unsafe {
            assert_eq!(plan(std::ptr::null_mut(), 1, 0, 0), -1);
            assert_eq!(plan(ptr, usize::MAX, 1, 0), -1);
            assert_eq!(plan(ptr, 3, 513, 0), -1);
            assert_eq!(plan(ptr, 3, 4, 8), -1);
            assert_eq!(plan(ptr, 3, 4, 0), 2);
        }
        assert_eq!(data, [14, 5, 0, 1, 0, 1, 0]);
    }
}
