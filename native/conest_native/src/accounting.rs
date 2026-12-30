use conest_core::accounting;
use std::mem::align_of;

fn maximum(kind: u8) -> Option<usize> {
    match kind {
        0 => Some(accounting::QUOTA_WORDS),
        1 => Some(accounting::SERVICE_WORDS),
        _ => None,
    }
}

/// Merge bounded accounting word records. Returns the output word count or
/// -2 for malformed records, invalid buffers or insufficient capacity.
///
/// # Safety
/// Non-null, aligned input buffers contain the declared numbers of words.
/// The output buffer is writable for capacity words. Inputs may alias output;
/// decoding finishes before any result is copied. Nothing is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_sync_accounting_merge_v1(
    kind: u8,
    a: *const i64,
    a_len: usize,
    b: *const i64,
    b_len: usize,
    output: *mut i64,
    capacity: usize,
) -> isize {
    let Some(maximum) = maximum(kind) else {
        return -2;
    };
    if a.is_null()
        || b.is_null()
        || output.is_null()
        || a_len == 0
        || b_len == 0
        || a_len > maximum
        || b_len > maximum
        || capacity > maximum
        || (a as usize) % align_of::<i64>() != 0
        || (b as usize) % align_of::<i64>() != 0
        || (output as usize) % align_of::<i64>() != 0
    {
        return -2;
    }
    let merged = unsafe {
        accounting::merge(
            kind,
            std::slice::from_raw_parts(a, a_len),
            std::slice::from_raw_parts(b, b_len),
        )
    };
    let Some(result) = merged else {
        return -2;
    };
    if capacity < result.len() {
        return -2;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(result.as_ptr(), output, result.len());
    }
    result.len() as isize
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn abi_merges_without_overrunning_and_accepts_input_aliases() {
        let mut a = [20, 1, 1, 0, 0, 0, 0, 0, 100, 0, -777];
        let b = [20, 1, 1, 0, 0, 0, 0, 0, 50, 0];
        let n = unsafe {
            conest_sync_accounting_merge_v1(0, a.as_ptr(), 10, b.as_ptr(), 10, a.as_mut_ptr(), 10)
        };
        assert_eq!(n, 10);
        assert_eq!(a[8], 100);
        assert_eq!(a[10], -777);
    }
    #[test]
    fn invalid_lengths_pointers_and_capacity_leave_output_untouched() {
        let a = [20, 0];
        let mut output = [-777; 3];
        for (kind, ptr, len, capacity) in [
            (0, std::ptr::null(), 2, 2),
            (0, a.as_ptr(), accounting::QUOTA_WORDS + 1, 2),
            (0, a.as_ptr(), 0, 2),
            (0, a.as_ptr(), 2, 1),
            (2, a.as_ptr(), 2, 2),
        ] {
            assert_eq!(
                unsafe {
                    conest_sync_accounting_merge_v1(
                        kind,
                        ptr,
                        len,
                        a.as_ptr(),
                        2,
                        output.as_mut_ptr(),
                        capacity,
                    )
                },
                -2
            );
            assert_eq!(output, [-777; 3]);
        }
    }
}
