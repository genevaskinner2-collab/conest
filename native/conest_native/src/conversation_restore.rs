use conest_core::conversation_restore::{
    BATCH, MAX_BODY, MAX_ID, SLOT, WIDTH, index_files, parse_control, repair,
};

/// Inspect only a bounded candidate from a legacy vault. Noncanonical
/// text, including a non-ASCII UTF-16 code unit, is always left visible.
///
/// # Safety
/// The caller lends `id_len + body_len` initialized aligned UTF-16 words.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_control_v1(
    buffer: *const u16,
    id_len: usize,
    body_len: usize,
) -> i64 {
    if buffer.is_null() || !buffer.is_aligned() || id_len > MAX_ID || body_len > MAX_BODY {
        return -1;
    }
    // SAFETY: both lengths are small and checked before addition.
    let input = unsafe { std::slice::from_raw_parts(buffer, id_len + body_len) };
    let mut bytes = [0_u8; MAX_ID + MAX_BODY];
    for (out, &unit) in bytes.iter_mut().zip(input) {
        if unit > 127 {
            return 0;
        }
        *out = unit as u8;
    }
    let Ok(text) = std::str::from_utf8(&bytes[..input.len()]) else {
        return 0;
    };
    let (id, body) = text.split_at(id_len);
    parse_control(id, body).unwrap_or(0)
}

/// Index the matching files first, then project affected historical rows.
/// The caller owns a local scratch table, discarded after one conversation.
///
/// # Safety
/// `buffer` must point to a writable aligned array of initialized i64s
/// covering `slots * SLOT + count * WIDTH` words for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_restore_v1(
    buffer: *mut i64,
    slots: usize,
    count: usize,
    read: i64,
    now: i64,
    files: u8,
) -> i32 {
    if buffer.is_null()
        || !buffer.is_aligned()
        || !(1..=BATCH).contains(&count)
        || slots > (isize::MAX as usize / size_of::<i64>() - count * WIDTH) / SLOT
        || files > 1
    {
        return -1;
    }
    // SAFETY: the initialized allocation is owned by the caller. Bounds
    // and alignment checked above, the two writable slices cannot overlap.
    let words = unsafe { std::slice::from_raw_parts_mut(buffer, slots * SLOT + count * WIDTH) };
    let (state, rows) = words.split_at_mut(slots * SLOT);
    let result = if files == 1 {
        index_files(state, rows)
    } else {
        repair(state, rows, read, now)
    };
    if result.is_some() { 0 } else { -1 }
}

#[cfg(test)]
mod tests {
    use super::{
        conest_conversation_control_v1 as parse, conest_conversation_restore_v1 as restore,
    };

    #[test]
    fn rejects_bad_pointers_and_counts_before_access() {
        let mut words = [0, 0, 0, 1, 1, 2];
        let ptr = words.as_mut_ptr();
        // SAFETY: all positive calls borrow exactly the six initialized words.
        unsafe {
            assert_eq!(restore(std::ptr::null_mut(), 0, 1, 0, 0, 0), -1);
            assert_eq!(restore(ptr, usize::MAX, 1, 0, 0, 0), -1);
            assert_eq!(restore(ptr, 1, 513, 0, 0, 0), -1);
            assert_eq!(restore(ptr, 1, 1, 0, 0, 2), -1);
            assert_eq!(restore(ptr, 1, 1, 0, 0, 1), 0);
            words[2..].copy_from_slice(&[0, 59, 9, 1]);
            assert_eq!(restore(ptr, 1, 1, 3, 4, 0), 0);
        }
        assert_eq!(words[2], 4);
    }

    #[test]
    fn non_ascii_units_are_never_truncated_to_control_bytes() {
        let id = "aprog-0123456789abcdef0123";
        let body = r#"{"attachmentId":"att-0123456789abcdef0123","received":1,"total":2}"#;
        let mut words: Vec<u16> = id.encode_utf16().chain(body.encode_utf16()).collect();
        // SAFETY: all positive calls use ASCII input lengths, each one UTF-16 unit.
        unsafe {
            assert_eq!(parse(std::ptr::null(), 0, 0), -1);
            assert_eq!(parse(words.as_ptr(), usize::MAX, 0), -1);
            assert_eq!(parse(words.as_ptr(), 0, usize::MAX), -1);
            assert_eq!(parse(words.as_ptr(), id.len(), body.len()), (2 << 32) | 1);
            words[1] += 256;
            assert_eq!(parse(words.as_ptr(), id.len(), body.len()), 0);
        }
    }
}
