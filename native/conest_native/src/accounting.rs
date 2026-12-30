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

/// Authentication and key access stay in the vault adapter. Compare the
/// complete authenticated generations before accepting automatic spending.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_accounting_recover_v1(
    primary: i64,
    primary_day: i64,
    checkpoint: i64,
    checkpoint_day: i64,
    receipt: i64,
    receipt_day: i64,
    matches: i64,
) -> i64 {
    accounting::recover(
        (primary, primary_day),
        (checkpoint, checkpoint_day),
        (receipt, receipt_day),
        matches,
    ) as i64
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_quota_settle_v1(
    flags: i64,
    ticket: i64,
    generation: i64,
    spent: i64,
    covered: i64,
    durable: i64,
    bytes: i64,
) -> i64 {
    accounting::settle(flags, ticket, generation, spent, covered, durable, bytes)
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

    #[test]
    fn metered_recovery_and_reservation_abi() {
        use conest_sync_accounting_recover_v1 as recover;
        use conest_sync_quota_settle_v1 as settle;
        assert_eq!(recover(0, -1, 0, -1, 0, -1, 0), 0);
        assert_eq!(recover(0, -1, 3, 7, 3, 7, 12), 1);
        assert_eq!(recover(2, 7, 3, 7, 3, 7, 13), 2);
        assert_eq!(recover(3, 7, 3, 7, 3, 8, 15), 3);
        assert_eq!(settle(4, 1, 1, 3, 7, 1, 2), 1 << 32 | 1);
        assert_eq!(settle(5, 1, 1, 1, 7, 1, 2), -1);
        assert_eq!(settle(4, 1, 1, 1, 7, 1, 2), -2);
    }
}
