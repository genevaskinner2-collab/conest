use conest_core::telegram::{MAX_CONTACTS, MAX_ROWS, Selection, directory, history};

fn packed(plan: Option<Selection>) -> i32 {
    plan.map_or(-1, |s| s.count as i32 | (i32::from(s.more) << 16))
}

fn valid(input: *const i64, rows: usize, out: *mut u32, limit: usize) -> bool {
    (1..=limit).contains(&rows)
        && !input.is_null()
        && input.is_aligned()
        && !out.is_null()
        && out.is_aligned()
}

/// Select one contact page. Bit 16 means more contacts remain.
///
/// # Safety
/// Caller provides separate aligned buffers of the indicated row count
/// for this synchronous call and holds the initialized output exclusively.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_directory_v1(
    actor: i64,
    offset: usize,
    input: *const i64,
    rows: usize,
    out: *mut u32,
) -> i32 {
    if !valid(input, rows, out, MAX_CONTACTS) {
        return -1;
    }
    // SAFETY: checked counts and caller-guaranteed disjoint ranges above.
    unsafe {
        packed(directory(
            actor,
            offset,
            std::slice::from_raw_parts(input, rows),
            std::slice::from_raw_parts_mut(out, rows),
        ))
    }
}

/// Select the live message window. Bit 16 reports eviction of older rows.
///
/// # Safety
/// Caller provides separate aligned buffers of the indicated row count
/// for this synchronous call and holds the initialized output exclusively.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_history_v1(
    input: *const i64,
    rows: usize,
    out: *mut u32,
) -> i32 {
    if !valid(input, rows, out, MAX_ROWS) {
        return -1;
    }
    // SAFETY: checked counts and caller-guaranteed disjoint ranges above.
    unsafe {
        packed(history(
            std::slice::from_raw_parts(input, rows),
            std::slice::from_raw_parts_mut(out, rows),
        ))
    }
}

/// A null target mask orders a complete dialog list. Otherwise select
/// destinations. Bit 16 identifies ties for compatibility ordering.
///
/// # Safety
/// Caller provides distinct, initialized, aligned buffers with the
/// indicated row count and exclusive access to the output for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_dialogs_v1(
    keys: *const i64,
    targets: *const u8,
    rows: usize,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{MAX_CHATS, dialogs};
    if !valid(keys, rows, out, MAX_CHATS) {
        return -1;
    }
    // SAFETY: bounded length and caller's valid independent arrays.
    unsafe {
        let flags = if targets.is_null() {
            None
        } else {
            Some(std::slice::from_raw_parts(targets, rows))
        };
        let result = dialogs(
            std::slice::from_raw_parts(keys, rows),
            flags,
            std::slice::from_raw_parts_mut(out, rows),
        );
        result.map_or(-1, |r| r.count as i32 | (i32::from(r.ties) << 16))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reject_invalid_arrays_and_report_continuation() {
        let ids = (1..=401).collect::<Vec<i64>>();
        let mut ix = [0u32; 401];
        // SAFETY: disjoint arrays. Invalid sizes and nulls reject without dereference.
        unsafe {
            assert_eq!(
                conest_telegram_directory_v1(1, 0, ids.as_ptr(), 26, ix.as_mut_ptr()),
                (1 << 16) | 24
            );
            assert_eq!((ix[0], ix[23]), (1, 24));
            assert_eq!(
                conest_telegram_directory_v1(1, 0, ids.as_ptr(), 257, ix.as_mut_ptr()),
                -1
            );
            assert_eq!(
                conest_telegram_history_v1(ids.as_ptr(), 401, ix.as_mut_ptr()),
                (1 << 16) | 400
            );
            assert_eq!((ix[0], ix[399]), (1, 400));
            assert_eq!(
                conest_telegram_history_v1(std::ptr::null(), 1, ix.as_mut_ptr()),
                -1
            );
        }
    }
}
