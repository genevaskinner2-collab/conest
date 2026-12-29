use conest_core::history_index::{MAX_ID_UNITS, MAX_ROWS, order, order_ids};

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

/// Resolve equal-time ids from terminal offsets into a shared UTF-16
/// buffer. Returns a permutation with bit 31 marking repeated keys.
///
/// # Safety
/// All buffers are aligned, non-overlapping and valid for this call.
/// `units` has `length` elements. The other buffers have `rows` initialized
/// elements each. The caller grants exclusive access to `positions`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_history_ties_v1(
    units: *const u16,
    length: usize,
    ends: *const u32,
    positions: *mut u32,
    rows: usize,
) -> i32 {
    if !(2..=MAX_ROWS).contains(&rows)
        || length > MAX_ID_UNITS
        || units.is_null()
        || !units.is_aligned()
        || ends.is_null()
        || !ends.is_aligned()
        || positions.is_null()
        || !positions.is_aligned()
    {
        return -1;
    }
    // SAFETY: checked counts and alignment, caller owns the disjoint buffers.
    let (text, offsets, output) = unsafe {
        (
            std::slice::from_raw_parts(units, length),
            std::slice::from_raw_parts(ends, rows),
            std::slice::from_raw_parts_mut(positions, rows),
        )
    };
    order_ids(text, offsets, output).map_or(-1, |n| n as i32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ties_validate_lengths_and_offsets() {
        let mut out = [0; 3];
        let text = [2, 3, 2];
        let ends = [1, 2, 3];
        // SAFETY: disjoint arrays. Oversized counts reject before borrowing.
        unsafe {
            let call = |n, count, out: &mut [u32; 3]| {
                conest_history_ties_v1(text.as_ptr(), n, ends.as_ptr(), out.as_mut_ptr(), count)
            };
            assert_eq!(call(3, 3, &mut out), 3);
            assert_eq!(out, [1, 0, (1 << 31) | 2]);
            assert_eq!(call(2, 3, &mut out), -1);
            assert_eq!(call(MAX_ID_UNITS + 1, 3, &mut out), -1);
            assert_eq!(call(3, MAX_ROWS + 1, &mut out), -1);
        }
    }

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

/// 1 folds a batch, 0 requires the complete deployed comparator, -1 rejects.
///
/// # Safety
/// `rows` contains 4 * count initialized words and `state` contains
/// `state_words` initialized, exclusively held words. The two ranges must
/// not overlap. Start a projection with zeroed state.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_history_read_v1(
    rows: *const i64,
    count: usize,
    state: *mut i64,
    state_words: usize,
    previous: i64,
    now: i64,
    through: i64,
) -> i32 {
    use conest_core::history_index::{
        READ_BATCH, READ_HEADER, READ_LANE, READ_SENDERS, ReadFold, read_prefix,
    };
    if rows.is_null()
        || state.is_null()
        || !rows.is_aligned()
        || !state.is_aligned()
        || !(1..=READ_BATCH).contains(&count)
        || !(READ_HEADER..=READ_HEADER + READ_LANE * READ_SENDERS).contains(&state_words)
    {
        return -1;
    }
    // SAFETY: checked sizes and the caller's separate borrowed buffers.
    let facts = unsafe { std::slice::from_raw_parts(rows.cast::<[i64; 4]>(), count) };
    // SAFETY: the initialized result buffer is exclusively held.
    let summary = unsafe { std::slice::from_raw_parts_mut(state, state_words) };
    match read_prefix(facts, summary, previous, now, through) {
        Some(ReadFold::Applied) => 1,
        Some(ReadFold::CompareTimeline) => 0,
        None => -1,
    }
}

#[test]
fn rejects_overlong_read_batches_and_undersized_state() {
    let row = [9, 8, 0, 2];
    let mut state = [0; 9];
    let ptr = state.as_mut_ptr();
    // SAFETY: invalid lengths are rejected before slicing. The last call
    // uses the exact lengths of these two local arrays.
    unsafe {
        assert_eq!(
            conest_history_read_v1(row.as_ptr(), 513, ptr, 9, 1, 10, 9),
            -1
        );
        assert_eq!(
            conest_history_read_v1(row.as_ptr(), 1, ptr, 5, 1, 10, 9),
            -1
        );
        assert_eq!(conest_history_read_v1(row.as_ptr(), 1, ptr, 9, 1, 10, 9), 1);
    }
    assert_eq!(state, [1, 1, 1, 9, 1, 8, 9, 9, 1]);
}

/// Return mutation in bits 0..2, arrival policy in 3..4, and mirror in bit 5.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_write_v1(length: i64, found: i64, flags: u16) -> i32 {
    use conest_core::history_index::{Arrival, HistoryWrite, Mutation};
    if flags >= 1024 {
        return -1;
    }
    let input = HistoryWrite {
        group: flags & 1 != 0,
        immutable: flags & 2 != 0,
        outbound: flags & 4 != 0,
        supplied_arrival: flags & 8 != 0,
        previous_arrival: flags & 16 != 0,
        body_changed: flags & 32 != 0,
        deletion_changed: flags & 64 != 0,
        edit_changed: flags & 128 != 0,
        reactions_changed: flags & 256 != 0,
    };
    let Some(change) = input.plan(length, found, flags & 512 != 0) else {
        return -1;
    };
    let action = match change.mutation {
        Mutation::Idle => 0,
        Mutation::CopyAppend => 1,
        Mutation::ShareAppend => 2,
        Mutation::Replace => 3,
        Mutation::Remove => 4,
    };
    let arrival = match change.arrival {
        Arrival::Supplied => 0,
        Arrival::Existing => 8,
        Arrival::Local => 16,
    };
    action | arrival | (i32::from(change.mirror) << 5)
}

#[test]
fn rejects_stale_history_positions_before_a_write() {
    assert_eq!(conest_history_write_v1(0, -1, 0), 17);
    assert_eq!(conest_history_write_v1(64, -1, 3), 50);
    assert_eq!(conest_history_write_v1(64, 0, 17), 11);
    assert_eq!(conest_history_write_v1(64, 0, 81), 43);
    assert_eq!(conest_history_write_v1(64, 64, 0), -1);
    assert_eq!(conest_history_write_v1(64, 0, 1024), -1);
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_direct_deletion_v1(flags: u8) -> i32 {
    use conest_core::history_index::{DeletionControl, DirectDeletion::*};
    if flags & !127 != 0 {
        return -1;
    }
    let control = DeletionControl {
        active: flags & 1 != 0,
        retiring: flags & 2 != 0,
        sender_bound: flags & 4 != 0,
        present: flags & 8 != 0,
        matching: flags & 16 != 0,
        same_record: flags & 32 != 0,
        linked: flags & 64 != 0,
    };
    match control.plan() {
        Ignore => 0,
        Remember => 1,
        Remove => 2,
        Withdraw => 3,
        Retire => 4,
    }
}
