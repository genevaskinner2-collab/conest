use conest_core::conversation_text_retry::{BATCH, DUE_FIELDS, candidates, due};

/// Compact eligible direct messages or group recipient slots in source order.
///
/// # Safety
/// The caller lends a writable, aligned array of `count` initialized u16s.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_text_retry_v1(
    buffer: *mut u16,
    count: usize,
    group: u8,
) -> i32 {
    if buffer.is_null() || !buffer.is_aligned() || !(1..=BATCH).contains(&count) || group > 1 {
        return -1;
    }
    // SAFETY: checked alignment and the fixed page bound before borrowing.
    let rows = unsafe { std::slice::from_raw_parts_mut(buffer, count) };
    candidates(rows, group != 0).map_or(-1, |n| n as i32)
}

/// Return due target ordinals in the first field of each output triple.
///
/// # Safety
/// The caller lends a writable, aligned array of `count` initialized i64 triples.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_text_due_v1(
    buffer: *mut i64,
    count: usize,
    force: u8,
) -> i32 {
    if buffer.is_null() || !buffer.is_aligned() || !(1..=BATCH).contains(&count) || force > 1 {
        return -1;
    }
    // SAFETY: triples share i64 alignment. The page bound caps the byte span.
    let rows = unsafe { std::slice::from_raw_parts_mut(buffer.cast::<[i64; DUE_FIELDS]>(), count) };
    due(rows, force != 0).map_or(-1, |n| n as i32)
}

#[cfg(test)]
mod tests {
    use super::{
        conest_conversation_text_due_v1 as due, conest_conversation_text_retry_v1 as candidates,
    };

    #[test]
    fn reject_invalid_views_before_borrow() {
        let mut words = [0_u16, 8, 9, 40];
        let mut rows = [0_i64, 0, 4, 9, 1, 8_000_000];
        // SAFETY: invalid lengths and pointers are rejected before use.
        // The two positive calls borrow the initialized arrays above.
        unsafe {
            assert_eq!(candidates(std::ptr::null_mut(), 1, 0), -1);
            assert_eq!(candidates(words.as_mut_ptr(), usize::MAX, 1), -1);
            assert_eq!(candidates(words.as_mut_ptr(), 0, 1), -1);
            assert_eq!(candidates(words.as_mut_ptr(), 1, 2), -1);
            assert_eq!(candidates(words.as_mut_ptr(), 4, 0), 2);
            assert_eq!(due(std::ptr::null_mut(), 1, 0), -1);
            assert_eq!(due(rows.as_mut_ptr(), 513, 0), -1);
            assert_eq!(due(rows.as_mut_ptr(), 0, 1), -1);
            assert_eq!(due(rows.as_mut_ptr(), 1, 2), -1);
            assert_eq!(due(rows.as_mut_ptr(), 2, 0), 1);
        }
        assert_eq!(&words[..2], &[1, 2]);
        assert_eq!(rows[0], 1);
    }
}
