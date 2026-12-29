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

/// Reconcile a send result and a possible early delivery update.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_delivery_v1(
    destination: i64,
    chat: i64,
    local_id: i64,
    outgoing_message: u8,
    state: u8,
    early: u8,
) -> i32 {
    conest_core::telegram::delivery(
        destination,
        chat,
        local_id,
        outgoing_message == 1,
        state,
        early,
    ) as i32
}

/// Return the number of bytes occupied by a packed Telegram voice waveform.
///
/// # Safety
/// Caller provides a readable count-byte input and a separate initialized
/// output of at least capacity bytes, exclusively held through this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_waveform_v1(
    input: *const u8,
    count: usize,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    use conest_core::telegram::{MAX_AMPLITUDES, WAVEFORM_BYTES, waveform};
    if count > MAX_AMPLITUDES || capacity != WAVEFORM_BYTES || input.is_null() || out.is_null() {
        return -1;
    }
    // SAFETY: bounded lengths with separate buffers supplied by the caller.
    unsafe {
        waveform(
            std::slice::from_raw_parts(input, count),
            std::slice::from_raw_parts_mut(out, capacity),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Select the first incoming row after an exact inbox marker.
///
/// # Safety
/// Caller provides aligned initialized read-only buffers for all rows
/// of the descending history page throughout this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_unread_v1(
    marker: i64,
    ids: *const i64,
    outgoing: *const u8,
    rows: usize,
) -> i32 {
    use conest_core::telegram::{MAX_UNREAD_ROWS, Unread, unread};
    if ids.is_null()
        || !ids.is_aligned()
        || outgoing.is_null()
        || !(1..=MAX_UNREAD_ROWS).contains(&rows)
    {
        return -1;
    }
    // SAFETY: bounded by MAX_UNREAD_ROWS with caller-owned input buffers.
    let plan = unsafe {
        unread(
            marker,
            std::slice::from_raw_parts(ids, rows),
            std::slice::from_raw_parts(outgoing, rows),
        )
    };
    match plan {
        Unread::Invalid => -1,
        Unread::Older => -2,
        Unread::Missing => -3,
        Unread::NoIncoming => -4,
        Unread::Candidate(index) => index as i32,
    }
}

/// Return the current session first, followed by remote devices.
///
/// # Safety
/// Caller provides a read-only buffer of rows * 3 aligned i64 values
/// and a separate exclusive initialized buffer of rows u32 indices.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_sessions_v1(
    input: *const i64,
    rows: usize,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{MAX_SESSIONS, sessions};
    if !valid(input, rows, out, MAX_SESSIONS) {
        return -1;
    }
    // SAFETY: [i64; 3] uses three contiguous i64 values per caller row.
    unsafe {
        sessions(
            std::slice::from_raw_parts(input.cast::<[i64; 3]>(), rows),
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Project an unread summary. A missing marker is represented by -1,
/// which is distinct from an explicit zero read boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_inbox_v1(
    prior: i64,
    floor: i64,
    current: u8,
    next: i64,
    marker: i64,
) -> i32 {
    if floor < -1 || current > 1 || (current == 1 && floor == -1) || marker < -1 {
        return 0;
    }
    conest_core::telegram::inbox(
        prior,
        (floor >= 0).then_some(floor),
        current == 1,
        next,
        (marker >= 0).then_some(marker),
    ) as i32
}

/// Validate reviewed contact IDs and map partial failures back to rows.
///
/// # Safety
/// Caller provides aligned input and writable initialized output buffers
/// for rows values. Failed IDs are readable for failed_rows values, or
/// null only when failed_rows is zero. All buffers remain disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_invites_v1(
    actor: i64,
    input: *const i64,
    rows: usize,
    failed: *const i64,
    failed_rows: usize,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::invites;
    if !valid(input, rows, out, MAX_CONTACTS)
        || failed_rows > rows
        || (failed_rows != 0 && (failed.is_null() || !failed.is_aligned()))
    {
        return -1;
    }
    // SAFETY: bounded counts, alignment and caller-owned disjoint ranges.
    unsafe {
        let failures = if failed_rows == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(failed, failed_rows)
        };
        invites(
            actor,
            std::slice::from_raw_parts(input, rows),
            failures,
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Return ordered bridge indices plus unread flags. The four leading words
/// report admissions, optional one-based title and saved sources, and late
/// incoming delivery. A count of -1 uses explicit per-row unread bits.
///
/// # Safety
/// Caller provides rows * 4 aligned i64 values and a disjoint, exclusively
/// writable buffer of rows + 4 initialized u32 values throughout the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_bridge_v1(
    input: *const i64,
    rows: usize,
    retained: usize,
    legacy_unread: i64,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{BRIDGE_BATCH, BRIDGE_HEADER, BRIDGE_WINDOW, bridge};
    if !valid(input, rows, out, BRIDGE_WINDOW + BRIDGE_BATCH) || legacy_unread < -1 {
        return -1;
    }
    let count = (legacy_unread >= 0).then_some(legacy_unread.min(BRIDGE_WINDOW as i64) as usize);
    // SAFETY: bounded lengths with separate buffers supplied by caller.
    unsafe {
        bridge(
            std::slice::from_raw_parts(input.cast::<[i64; 4]>(), rows),
            retained,
            count,
            std::slice::from_raw_parts_mut(out, rows + BRIDGE_HEADER),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Bounded per-login notification index. Operation 0 observes a group
/// batch and returns a one-based added index (zero means no offer) plus
/// bit 16 when the prior notification must be retired. Operations 1 and
/// 2 withdraw or check a chat/message pair.
///
/// # Safety
/// Caller provides exclusive access to 1536 aligned i64 words, initially
/// zero. The first 1024 words are reserved for state. Added IDs, then
/// removed IDs, occupy the tail for this synchronous call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_notices_v1(
    state: *mut i64,
    words: usize,
    operation: u8,
    key: i64,
    value: i64,
    added: usize,
    removed: usize,
) -> i32 {
    use conest_core::telegram::{NOTICE_LIMIT, NoticeReplay};
    if state.is_null()
        || !state.is_aligned()
        || words != 6 * NOTICE_LIMIT
        || added > NOTICE_LIMIT
        || removed > NOTICE_LIMIT
    {
        return -1;
    }
    // SAFETY: bounded, disjoint slices within the caller's initialized range.
    let (pairs, input) = unsafe {
        (
            std::slice::from_raw_parts_mut(state.cast::<[i64; 2]>(), NOTICE_LIMIT * 2),
            std::slice::from_raw_parts(state.add(4 * NOTICE_LIMIT), added + removed),
        )
    };
    let Some(mut replay) = NoticeReplay::from_state(pairs) else {
        return -1;
    };
    match operation {
        0 => {
            let (new, retired) = input.split_at(added);
            replay
                .observe(key, value, new, retired)
                .map_or(-1, |decision| {
                    (i32::from(decision.remove_prior) << 16)
                        | decision.offer.map_or(0, |i| i as i32 + 1)
                })
        }
        1 => {
            replay.withdraw(key, value);
            0
        }
        2 => i32::from(replay.allowed(key, value)),
        _ => -1,
    }
}

/// Return the selected TDLib photo row or -1 if none is eligible.
///
/// # Safety
/// Caller provides a readable, aligned range of rows tuples containing
/// file ID, byte count, width and height in that order.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_photo_v1(input: *const i64, rows: usize) -> i32 {
    use conest_core::telegram::{MAX_PHOTO_SIZES, photo};
    if !(1..=MAX_PHOTO_SIZES).contains(&rows) || input.is_null() || !input.is_aligned() {
        return -1;
    }
    // SAFETY: bounded count and caller-provided aligned four-field tuples.
    let sizes = unsafe { std::slice::from_raw_parts(input.cast::<[i64; 4]>(), rows) };
    photo(sizes).map_or(-1, |i| i as i32)
}

/// Evaluate a literal filter. Input starts with length folded UTF-16 units,
/// followed by length original units in transform mode (capacity nonzero).
/// -1 is invalid, -2 blocked, -3 unchanged. Nonnegative values are the
/// exact output length; insufficient capacity leaves the output untouched.
///
/// # Safety
/// Caller holds readable aligned input and program areas of the lengths
/// described above, and a disjoint writable output of capacity UTF-16
/// units, which may be null only in filter-only mode.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_rules_v1(
    input: *const u16,
    length: usize,
    program: *const u16,
    units: usize,
    out: *mut u16,
    capacity: usize,
) -> i32 {
    use conest_core::telegram::{MAX_RULE_UNITS, RuleResult, rules};
    if length > MAX_RULE_UNITS
        || units > MAX_RULE_UNITS
        || capacity > MAX_RULE_UNITS
        || input.is_null()
        || !input.is_aligned()
        || program.is_null()
        || !program.is_aligned()
        || (capacity > 0 && (out.is_null() || !out.is_aligned()))
    {
        return -1;
    }
    // SAFETY: count limits checked above; caller supplies all ranges.
    let plan = unsafe {
        let folded = std::slice::from_raw_parts(input, length);
        let source = (capacity > 0).then(|| std::slice::from_raw_parts(input.add(length), length));
        rules(folded, source, std::slice::from_raw_parts(program, units))
    };
    match plan {
        None => -1,
        Some(RuleResult::Blocked) => -2,
        Some(RuleResult::Unchanged) => -3,
        Some(RuleResult::Replaced(text)) => {
            if text.len() <= capacity && !text.is_empty() {
                // SAFETY: distinct buffer with checked capacity.
                unsafe { std::ptr::copy_nonoverlapping(text.as_ptr(), out, text.len()) };
            }
            text.len() as i32
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notice_index_uses_one_bounded_buffer() {
        let mut words = [0i64; 1536];
        words[1024..1027].copy_from_slice(&[4, 6, 5]);
        let ptr = words.as_mut_ptr();
        // SAFETY: the initialized array has exactly the contract length.
        unsafe {
            assert_eq!(
                conest_telegram_notices_v1(ptr, 1536, 0, 9, 5, 2, 1),
                (1 << 16) | 2
            );
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 0, 9, 5, 2, 0), 0);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 1, 7, 9, 0, 0), 0);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 2, 7, 9, 0, 0), 0);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 2, 7, 10, 0, 0), 1);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 0, 9, 5, 257, 0), -1);
            assert_eq!(conest_telegram_notices_v1(ptr, 1, 0, 9, 5, 0, 0), -1);
        }
    }

    #[test]
    fn report_exact_filtered_length_before_writing() {
        let input = [97u16, 97, 65, 65];
        let rules = [0u16, 1, 97, 2, 66, 66, 2, 98, 98];
        let mut output = [0u16; 4];
        // SAFETY: disjoint arrays. Two folded and two original units.
        unsafe {
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len(),
                    output.as_mut_ptr(),
                    3
                ),
                4
            );
            assert_eq!(output, [0; 4]);
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len(),
                    output.as_mut_ptr(),
                    4
                ),
                4
            );
            assert_eq!(output, [66; 4]);
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len() - 1,
                    output.as_mut_ptr(),
                    4
                ),
                -1
            );
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len(),
                    std::ptr::null_mut(),
                    1
                ),
                -1
            );
        }
    }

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
