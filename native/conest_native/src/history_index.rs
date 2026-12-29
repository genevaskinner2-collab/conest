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

/// Low bits are the admission and overlay compaction flag. The upper
/// bits count retired oldest entries after applying the observation.
#[unsafe(no_mangle)]
pub extern "C" fn conest_seen_observation_v1(
    length: i64,
    capacity: i64,
    edits: i64,
    flags: u8,
) -> i64 {
    use conest_core::history_index::{Observation::*, observe};
    if flags & !3 != 0 {
        return -1;
    }
    let (Ok(length), Ok(capacity), Ok(edits)) =
        (length.try_into(), capacity.try_into(), edits.try_into())
    else {
        return -1;
    };
    let Some(change) = observe(length, capacity, edits, flags & 1 != 0, flags & 2 != 0) else {
        return -1;
    };
    let action = match change.observation {
        Duplicate => 0,
        Insert => 1,
        Refresh => 2,
    };
    action | (i64::from(change.compact) << 2) | (i64::from(change.expire) << 3)
}

#[test]
fn observation_flags_are_bounded_and_do_not_mix_queues() {
    assert_eq!(conest_seen_observation_v1(50, 50, 0, 0), 49);
    assert_eq!(conest_seen_observation_v1(50, 50, 0, 2), 0);
    assert_eq!(conest_seen_observation_v1(50, 50, 0, 1), 9);
    assert_eq!(conest_seen_observation_v1(50, 50, 128, 3), 6);
    assert_eq!(conest_seen_observation_v1(1, -1, 0, 1), -1);
    assert_eq!(conest_seen_observation_v1(1, 1, 0, 4), -1);
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_history_clock_v1(
    event: u8,
    previous: i64,
    candidate: i64,
    edge: i64,
) -> i64 {
    use conest_core::history_index::{ReadClock::*, adjust_clock};
    let event = match event {
        0 => RestoreMark,
        1 => RestoreArrival,
        2 => Import,
        _ => return i64::MAX,
    };
    adjust_clock(event, previous, candidate, edge).unwrap_or(i64::MAX)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_history_control_v1(
    flags: u16,
    blocks: i64,
    received: i64,
    total: i64,
) -> i32 {
    if flags & !511 != 0 || (flags & 256 == 0 && (received != 0 || total != 0)) {
        return -1;
    }
    let row = conest_core::history_index::LegacyControl {
        direct: flags & 1 != 0,
        paired: flags & 2 != 0,
        own: flags & 4 != 0,
        incoming: flags & 8 != 0,
        seen: flags & 16 != 0,
        plain: flags & 32 != 0,
        legacy_file: flags & 64 != 0,
        sending_file: flags & 128 != 0,
        blocks,
        progress: (flags & 256 != 0).then_some((received, total)),
    };
    i32::from(row.suppress())
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_history_join_v1(flags: u16) -> i32 {
    use conest_core::history_index::{Join, join_device};
    match join_device(flags) {
        Some(Join::Ignore) => 0,
        Some(Join::Add) => 1,
        Some(Join::Refresh) => 2,
        Some(Join::Absorb) => 3,
        None => -1,
    }
}

/// Nonnegative visible count, -2 for a full host comparison, -1 for
/// malformed input. No partial result may be used on either negative code.
///
/// # Safety
/// Caller supplies count initialized pairs of signed 64-bit facts and a
/// separate exclusive buffer of count initialized u32 output positions.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_history_timeline_v1(
    facts: *const i64,
    positions: *mut u32,
    count: usize,
) -> i32 {
    use conest_core::history_index::{Timeline, timeline};
    if !(1..=MAX_ROWS).contains(&count)
        || facts.is_null()
        || !facts.is_aligned()
        || positions.is_null()
        || !positions.is_aligned()
    {
        return -1;
    }
    // SAFETY: checked count and alignment. The caller owns disjoint
    // buffers for this synchronous projection.
    let (rows, out) = unsafe {
        (
            std::slice::from_raw_parts(facts.cast::<[i64; 2]>(), count),
            std::slice::from_raw_parts_mut(positions, count),
        )
    };
    match timeline(rows, out) {
        Some(Timeline::Ordered(count)) => count as i32,
        Some(Timeline::Compare) => -2,
        None => -1,
    }
}

#[test]
fn timeline_ffi_does_not_read_an_oversized_buffer() {
    let rows = [1, 10, 0, 3, 1, 2];
    let mut out = [0; 3];
    // SAFETY: these are disjoint initialized buffers for the first call.
    // The remaining invalid counts are rejected before creating slices.
    unsafe {
        assert_eq!(
            conest_history_timeline_v1(rows.as_ptr(), out.as_mut_ptr(), 3),
            2
        );
        assert_eq!(&out[..2], &[2, 0]);
        assert_eq!(
            conest_history_timeline_v1(rows.as_ptr(), out.as_mut_ptr(), MAX_ROWS + 1),
            -1
        );
        assert_eq!(
            conest_history_timeline_v1(rows.as_ptr(), out.as_mut_ptr(), 0),
            -1
        );
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_history_read_boundary_v1(flags: u8) -> i32 {
    use conest_core::history_index::{ReadBoundary, read_boundary};
    match read_boundary(flags) {
        Some(ReadBoundary::Ignore) => 0,
        Some(ReadBoundary::Dismiss) => 1,
        Some(ReadBoundary::Mark) => 2,
        None => -1,
    }
}
