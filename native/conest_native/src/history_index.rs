use conest_core::history_index::{MAX_ROWS, order};

const TIES: i32 = 1 << 29;

/// The returned count uses bit 29 to indicate equal timestamps. The caller
/// must apply the deployed UTF-16 comparison to those runs. -1 rejects input.
///
/// # Safety
/// The buffers are aligned, non-overlapping and valid for `rows` initialized
/// elements throughout the synchronous call. The output is exclusively held.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_history_order_v1(
    timestamps: *const i64,
    ordinals: *mut u32,
    rows: usize,
) -> i32 {
    if rows == 0
        || rows > MAX_ROWS
        || timestamps.is_null()
        || ordinals.is_null()
        || !timestamps.is_aligned()
        || !ordinals.is_aligned()
    {
        return -1;
    }
    // SAFETY: checked sizes and the caller's separate borrowed buffers.
    let stamps = unsafe { std::slice::from_raw_parts(timestamps, rows) };
    // SAFETY: the initialized result buffer is exclusively held.
    let result = unsafe { std::slice::from_raw_parts_mut(ordinals, rows) };
    match order(stamps, result) {
        Some(index) => index.length as i32 | if index.ties { TIES } else { 0 },
        None => -1,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn count_flags_and_invalid_calls() {
        let mut out = [0; 4];
        let times = [1, i64::MIN, 5, 1];
        // SAFETY: disjoint arrays. Oversized and null calls reject before borrowing.
        unsafe {
            assert_eq!(
                conest_history_order_v1(times.as_ptr(), out.as_mut_ptr(), 4),
                TIES | 3
            );
            assert_eq!(&out[..3], &[2, 0, 3]);
            assert_eq!(
                conest_history_order_v1(times.as_ptr(), out.as_mut_ptr(), 3),
                2
            );
            assert_eq!(
                conest_history_order_v1(times.as_ptr(), out.as_mut_ptr(), MAX_ROWS + 1),
                -1
            );
            assert_eq!(
                conest_history_order_v1(std::ptr::null(), out.as_mut_ptr(), 4),
                -1
            );
        }
    }
}
