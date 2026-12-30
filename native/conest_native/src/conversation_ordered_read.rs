/// Fold a bounded page into a carried read mark. Words zero and one hold
/// the carried mark and the last eligible one-based ordinal in this page.
/// The remaining triples are compacted to the newest ordinal per sender.
///
/// # Safety
/// The caller lends an aligned writable array of `2 + 3 * count`
/// initialized i64 values for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_ordered_read_v1(
    buffer: *mut i64,
    count: usize,
    previous: i64,
    now: i64,
    through: i64,
    receipts: u8,
) -> i32 {
    use conest_core::conversation_ordered_read::{FIELDS, ordered_read};
    use conest_core::history_index::READ_BATCH;
    if buffer.is_null()
        || !buffer.is_aligned()
        || !(1..=READ_BATCH).contains(&count)
        || receipts > 1
    {
        return -1;
    }
    // SAFETY: count and alignment checked above. Header and rows are
    // disjoint views inside the caller's initialized page.
    let data = unsafe { std::slice::from_raw_parts_mut(buffer, 2 + FIELDS * count) };
    let (meta, data) = data.split_at_mut(2);
    let (rows, _) = data.as_chunks_mut::<FIELDS>();
    let Some(page) = ordered_read(rows, previous, now, through, meta[0], receipts != 0) else {
        return -1;
    };
    meta[0] = page.mark;
    meta[1] = page.last as i64;
    page.senders as i32
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_ordered_read_v1 as fold;

    #[test]
    fn header_and_output_share_one_checked_allocation() {
        let mut data = [0, 0, 7, 3, 0, 8, 4, 1, 7, 5, 0];
        let ptr = data.as_mut_ptr();
        // SAFETY: invalid lengths are rejected before use. The positive
        // probe borrows exactly the three initialized triples above.
        unsafe {
            assert_eq!(fold(std::ptr::null_mut(), 1, 0, 9, 8, 1), -1);
            assert_eq!(fold(ptr, usize::MAX, 0, 9, 8, 1), -1);
            assert_eq!(fold(ptr, 0, 0, 9, 8, 1), -1);
            assert_eq!(fold(ptr, 1, 0, 9, 8, 2), -1);
            assert_eq!(fold(ptr, 3, 0, 9, 8, 1), 2);
        }
        assert_eq!([data[0], data[1], data[2], data[5]], [5, 3, 2, 1]);
    }
}
