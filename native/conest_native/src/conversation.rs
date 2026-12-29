use conest_core::conversation::{MAX_QUERY, MAX_ROWS, MAX_TERMS, MAX_TEXT, search};

/// Nonnegative bit mask of rows matching every term. -1 rejects a batch.
///
/// # Safety
/// Caller supplies aligned, initialized buffers valid for the duration of
/// this call. `units` has `length` elements and `ends` has `terms + rows`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_search_v1(
    units: *const u16,
    length: usize,
    ends: *const u32,
    terms: usize,
    rows: usize,
) -> i64 {
    if !(1..=MAX_TERMS).contains(&terms)
        || !(1..=MAX_ROWS).contains(&rows)
        || !(1..=MAX_QUERY + MAX_TEXT).contains(&length)
        || units.is_null()
        || !units.is_aligned()
        || ends.is_null()
        || !ends.is_aligned()
    {
        return -1;
    }
    // SAFETY: alignment and lengths were checked above. Both slices are
    // immutable and borrowed only until the synchronous return.
    let (text, offsets) = unsafe {
        (
            std::slice::from_raw_parts(units, length),
            std::slice::from_raw_parts(ends, terms + rows),
        )
    };
    search(text, offsets, terms).map_or(-1, |mask| mask as i64)
}

/// Fold up to 512 rows into the caller's six-word conversation summary.
/// Returns 1 on success, 0 to use the exact legacy comparator, -1 on error.
///
/// # Safety
/// Caller provides aligned, separate initialized buffers for `count`
/// triples and six state words. State is exclusively borrowed for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_preview_v1(
    rows: *const i64,
    count: usize,
    read_through: i64,
    state: *mut i64,
) -> i32 {
    use conest_core::conversation::{
        PREVIEW_BATCH, PREVIEW_FIELDS, PREVIEW_STRIDE, Preview, preview,
    };
    if !(1..=PREVIEW_BATCH).contains(&count)
        || rows.is_null()
        || !rows.is_aligned()
        || state.is_null()
        || !state.is_aligned()
    {
        return -1;
    }
    // SAFETY: checked counts and alignment; differently borrowed storage.
    let (facts, result) = unsafe {
        (
            std::slice::from_raw_parts(rows.cast::<[i64; PREVIEW_STRIDE]>(), count),
            &mut *state.cast::<[i64; PREVIEW_FIELDS]>(),
        )
    };
    match preview(facts, read_through, *result) {
        Some(Preview::Summary(summary)) => {
            *result = summary;
            1
        }
        Some(Preview::FullComparison) => 0,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_transition_v1(current: u8, requested: u8, flags: u8) -> i32 {
    conest_core::conversation::transition(current, requested, flags).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_aggregate_v1(mask: u8) -> i32 {
    conest_core::conversation::aggregate(mask).map_or(-1, i32::from)
}

/// # Safety
/// Caller provides a readable buffer of `count` one-byte delivery facts.
/// The buffer may be null for a single-row change with `count == 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_delivery_v1(
    rows: *const u8,
    count: usize,
    previous: i64,
    removed: i32,
    added: i32,
) -> i64 {
    use conest_core::conversation::{DELIVERY_BATCH, delivery};
    let facts = if count == 0 {
        &[]
    } else if count > DELIVERY_BATCH || rows.is_null() {
        return -1;
    } else {
        // SAFETY: bounded readable records borrowed for this call only.
        unsafe { std::slice::from_raw_parts(rows, count) }
    };
    delivery(facts, previous, removed, added).unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_returns_no_partial_state_on_unresolved_group_order() {
        let mut state = [0; 6];
        let entries = [3, 1, 5, 3, 1, 6];
        // SAFETY: two initialized triples, independently borrowed output.
        unsafe {
            assert_eq!(
                conest_conversation_preview_v1(entries.as_ptr(), 2, 0, state.as_mut_ptr()),
                0
            );
            assert_eq!(state, [0; 6]);
            assert_eq!(
                conest_conversation_preview_v1(entries.as_ptr(), 1, 0, state.as_mut_ptr()),
                1
            );
            assert_eq!(state, [1, 1, 1, 1, 1, 12]);
        }
    }

    #[test]
    fn one_mask_preserves_row_positions() {
        let units = [3, 1, 3, 3];
        let ends = [1, 2, 3, 4];
        // SAFETY: the inputs are complete. Excess counts reject before reads.
        unsafe {
            let call =
                |count| conest_conversation_search_v1(units.as_ptr(), 4, ends.as_ptr(), 1, count);
            assert_eq!(call(3), 6);
            assert_eq!(call(MAX_ROWS + 1), -1);
            assert_eq!(
                conest_conversation_search_v1(std::ptr::null(), 4, ends.as_ptr(), 1, 3),
                -1
            );
        }
    }
}
