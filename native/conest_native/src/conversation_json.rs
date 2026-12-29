use conest_core::conversation_json::{MAX_INPUT, MAX_OUTPUT, encode};

/// Upper 32 bits give the escaped UTF-8 length in a JSON string. Lower
/// 32 bits give bytes written. A zero result requires the deployed writer.
///
/// # Safety
/// Caller provides an aligned initialized input and an exclusive initialized
/// output of the declared lengths with no overlap for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_json_v1(
    units: *const u16,
    count: usize,
    output: *mut u8,
    capacity: usize,
) -> i64 {
    if units.is_null()
        || !units.is_aligned()
        || !(1..=MAX_INPUT).contains(&count)
        || output.is_null()
        || !(1..=MAX_OUTPUT).contains(&capacity)
    {
        return 0;
    }
    // SAFETY: bounded synchronous borrows of caller-provided disjoint slices.
    let (source, target) = unsafe {
        (
            std::slice::from_raw_parts(units, count),
            std::slice::from_raw_parts_mut(output, capacity),
        )
    };
    encode(source, target).map_or(0, |row| {
        ((row.quoted_bytes as i64) << 32) | row.bytes as i64
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_empty_or_oversized_storage_before_borrow() {
        let input = [0; 1];
        let mut output = [0; 1];
        // SAFETY: all lengths are invalid and rejected without dereferencing.
        unsafe {
            assert_eq!(
                conest_conversation_json_v1(input.as_ptr(), 0, output.as_mut_ptr(), 1),
                0
            );
            assert_eq!(
                conest_conversation_json_v1(input.as_ptr(), 1, output.as_mut_ptr(), MAX_OUTPUT + 1),
                0
            );
        }
    }
}
