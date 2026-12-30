/// The caller owns an optional running total plus sender counters followed
/// by one to 512 rows. The first word of each row becomes a retention bit.
/// Only publish after every chunk returns zero. One preserves an existing
/// lease, two rejects the incoming envelope, and negative means malformed.
///
/// # Safety
/// `buffer` must point to a writable aligned array of initialized i64s
/// covering `counters + count * WIDTH` words for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_parked_v1(
    buffer: *mut i64,
    counters: usize,
    count: usize,
) -> i32 {
    use conest_core::conversation_parked::{BATCH, ParkedResult, WIDTH, retain};
    if buffer.is_null()
        || !buffer.is_aligned()
        || !(1..=BATCH).contains(&count)
        || counters > isize::MAX as usize / size_of::<i64>() - count * WIDTH
    {
        return -1;
    }
    // SAFETY: null, alignment and byte length checked above. The caller
    // supplies the live initialized allocation. Splitting prevents overlap.
    let words = unsafe { std::slice::from_raw_parts_mut(buffer, counters + count * WIDTH) };
    let (state, rows) = words.split_at_mut(counters);
    match retain(state, rows) {
        Some(ParkedResult::Applied) => 0,
        Some(ParkedResult::Duplicate) => 1,
        Some(ParkedResult::Rejected) => 2,
        None => -1,
    }
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_parked_v1 as project;

    #[test]
    fn parked_buffer_and_sentinels_match_the_host_contract() {
        let mut data = [0, 0, 1, 65536, 0, 0, 1, 1, 0, 3];
        let ptr = data.as_mut_ptr();
        // SAFETY: invalid lengths and null pointers are rejected before use.
        unsafe {
            assert_eq!(project(std::ptr::null_mut(), 0, 1), -1);
            assert_eq!(project(ptr, usize::MAX, 1), -1);
            assert_eq!(project(ptr, 2, 0), -1);
            assert_eq!(project(ptr, 0, 513), -1);
            assert_eq!(project(ptr, 2, 2), 0);
        }
        assert_eq!(data, [65536, 65536, 1, 65536, 0, 0, 0, 1, 0, 3]);
    }
}
