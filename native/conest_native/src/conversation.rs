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

/// 0 needs the full comparator. Otherwise bit 0 means accepted, bit 1
/// replaces the maximum and bit 2 increments the unread badge.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_append_v1(
    last_kind: i64,
    last_key: i64,
    kind: i64,
    key: i64,
    arrived: i64,
    read_through: i64,
) -> i32 {
    use conest_core::conversation::{PreviewStep, advance_preview};
    match advance_preview(last_kind, last_key, [kind, key, arrived], read_through) {
        None => -1,
        Some(PreviewStep::Compare) => 0,
        Some(PreviewStep::Append { latest, unread }) => {
            1 | (i32::from(latest) << 1) | (i32::from(unread) << 2)
        }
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

/// Return the number of ordered local ordinals written to the front of
/// the page, or -1 to discard the entire read projection.
///
/// # Safety
/// The caller lends a writable, aligned array of `count` initialized u16s.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_read_rows_v1(
    rows: *mut u16,
    count: usize,
    group: u8,
) -> i32 {
    use conest_core::conversation::{DELIVERY_BATCH, read_rows};
    if rows.is_null() || !rows.is_aligned() || !(1..=DELIVERY_BATCH).contains(&count) || group > 1 {
        return -1;
    }
    // SAFETY: count and alignment checked above. The exclusive borrow
    // ends before returning to the synchronous caller.
    let facts = unsafe { std::slice::from_raw_parts_mut(rows, count) };
    read_rows(facts, group != 0).map_or(-1, |n| n as i32)
}

#[cfg(test)]
#[test]
fn read_pages_validate_the_borrow_and_compact_in_place() {
    let mut words = [11, 0, 40, 56, 75, 107];
    let data = words.as_mut_ptr();
    // SAFETY: all invalid probes are rejected before borrowing. The valid
    // call uses exactly the six initialized words in the array.
    unsafe {
        assert_eq!(
            conest_conversation_read_rows_v1(std::ptr::null_mut(), 1, 0),
            -1
        );
        assert_eq!(conest_conversation_read_rows_v1(data, 0, 0), -1);
        assert_eq!(conest_conversation_read_rows_v1(data, 513, 0), -1);
        assert_eq!(conest_conversation_read_rows_v1(data, 6, 2), -1);
        assert_eq!(conest_conversation_read_rows_v1(data, 6, 1), 3);
    }
    assert_eq!(&words[..3], &[0, 2, 5]);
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

/// Receipt admission after decryption and peer ownership validation.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_admit_receipt_v1(flags: u8, state: u8) -> i32 {
    use conest_core::conversation::{ReceiptAction::*, admit_receipt};
    match admit_receipt(flags, state) {
        Reject => 0,
        Control => 1,
        PriorOnly => 2,
        Record => 3,
    }
}

/// # Safety
/// The caller lends a mutable buffer of `count` one-byte delivery facts.
/// On success it contains one ReceiptDelivery code for each input row.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_conversation_deliveries_v1(
    rows: *mut u8,
    count: usize,
    flags: u8,
) -> i32 {
    use conest_core::conversation::{MAX_DELIVERIES, delivered_batch};
    if rows.is_null() || !(1..=MAX_DELIVERIES).contains(&count) || flags > 3 {
        return -1;
    }
    let rows = unsafe { std::slice::from_raw_parts_mut(rows, count) };
    if delivered_batch(rows, flags & 1 != 0, flags & 2 != 0) {
        0
    } else {
        -1
    }
}

/// A local edit returns milliseconds shifted left by one plus its enqueue
/// bit. The other operations return zero on acceptance. Negative results
/// distinguish invalid inputs, unavailable rows, cancellation and staleness.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_edit_v1(
    operation: u8,
    flags: u16,
    previous_us: i64,
    candidate_us: i64,
    stamp_ms: i64,
) -> i64 {
    use conest_core::conversation::{Edit, Revision};
    if flags >= 512 {
        return -1;
    }
    let row = Revision {
        present: flags & 1 != 0,
        outbound: flags & 2 != 0,
        deleted: flags & 4 != 0,
        canceled: flags & 8 != 0,
        pending: flags & 16 != 0,
        saved: flags & 32 != 0,
        blank: flags & 64 != 0,
        same_body: flags & 128 != 0,
        bound: flags & 256 != 0,
        previous_us,
        candidate_us,
    };
    let decision = match operation {
        0 => row.local(stamp_ms),
        1 => Some(row.incoming()),
        2 => Some(row.still_current(true)),
        3 => Some(row.still_current(false)),
        _ => None,
    };
    match decision {
        None => -1,
        Some(Edit::Unavailable) => -2,
        Some(Edit::Canceled) => -3,
        Some(Edit::Empty) => -4,
        Some(Edit::Stale) => -5,
        Some(Edit::Apply) => 0,
        Some(Edit::Local { millis, publish }) => millis * 2 + i64::from(publish),
    }
}

/// The active bit is the current state when toggling locally and the
/// requested state on receipt. Codes 6 and 7 advance the prior clock by 1us.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_reaction_v1(
    flags: u8,
    units: usize,
    previous_us: i64,
    offered_us: i64,
) -> i32 {
    use conest_core::conversation::{Reaction, ReactionInput};
    if flags >= 64 {
        return -1;
    }
    let input = ReactionInput {
        local: flags & 1 != 0,
        present: flags & 2 != 0,
        deleted: flags & 4 != 0,
        blocked: flags & 8 != 0,
        active: flags & 16 != 0,
        bound: flags & 32 != 0,
        units,
        previous_us,
        offered_us,
    };
    match input.decide() {
        Reaction::Ignore => 0,
        Reaction::Hold => 1,
        Reaction::Invalid => 2,
        Reaction::Unavailable => 3,
        Reaction::Apply { active, advance } => 4 + i32::from(!active) + 2 * i32::from(advance),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notice_versions_agree_on_exact_windows_and_legacy_tie_fallback() {
        let tied = [2, 2, 2, 2, 2, 2];
        let later = [3, 3, 2, 4, 4, 2, 5, 5, 2, 6, 6, 2, 7, 7, 2];
        let mut state = [0; conest_core::conversation::NOTICE_STATE];
        let mut old = state;
        // SAFETY: the two disjoint states and complete triples are live.
        unsafe {
            let mut run = |ptr, count| conest_notification_tail_v2(ptr, count, state.as_mut_ptr());
            assert_eq!(run(std::ptr::null(), 1), -1);
            assert_eq!(run(tied.as_ptr(), 513), -1);
            assert_eq!(run(tied.as_ptr(), 2), 2);
            assert_eq!(
                conest_notification_tail_v1(tied.as_ptr(), 2, old.as_mut_ptr()),
                0
            );
            assert_eq!(run(later.as_ptr(), 5), 1);
            assert_eq!(state[0], 7);
            assert_eq!(state[6], 3);
            assert_eq!(state[14], 7);
        }
    }

    #[test]
    fn delivery_buffers_are_bounded_and_preserve_wire_order() {
        let mut rows = [7, 7, 92, 28, 24, 88];
        let ptr = rows.as_mut_ptr();
        // SAFETY: null and oversized inputs are rejected before use.
        unsafe {
            assert_eq!(
                conest_conversation_deliveries_v1(std::ptr::null_mut(), 1, 0),
                -1
            );
            assert_eq!(conest_conversation_deliveries_v1(ptr, 0, 0), -1);
            assert_eq!(conest_conversation_deliveries_v1(ptr, 66, 0), -1);
            assert_eq!(conest_conversation_deliveries_v1(ptr, 6, 4), -1);
            assert_eq!(conest_conversation_deliveries_v1(ptr, 6, 2), 0);
        }
        assert_eq!(rows, [1, 0, 2, 3, 4, 5]);
    }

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

/// Decision for an explicit handoff of one pending text to Matrix.
#[unsafe(no_mangle)]
pub extern "C" fn conest_plain_matrix_v1(stage: u8, state: u8, flags: u8) -> i32 {
    use conest_core::conversation::{PlainMatrix::*, plain_matrix};
    match plain_matrix(stage, state, flags) {
        Some(Refuse) => 0,
        Some(Claim) => 1,
        Some(Dispatch) => 2,
        Some(Relayed) => 3,
        Some(KeepReceipt) => 4,
        Some(Release) => 5,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_quiet_hours_v1(
    days: u8,
    weekday: u8,
    minute: u16,
    start: u16,
    end: u16,
) -> i32 {
    conest_core::conversation::quiet_hours(days, weekday, minute, start, end).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_notification_v1(flags: u8, preview: u8) -> i32 {
    use conest_core::conversation::{Notification::*, notification};
    match notification(flags, preview) {
        Some(Skip) => 0,
        Some(Generic) => 1,
        Some(Sender) => 2,
        Some(Full) => 3,
        None => -1,
    }
}

/// 1 accepted the batch, 0 requests full timeline ordering, -1 rejects.
///
/// # Safety
/// Caller provides 3 * count initialized words and a separate, exclusive
/// initialized NOTICE_STATE-word buffer for this synchronous invocation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_notification_tail_v1(
    rows: *const i64,
    count: usize,
    state: *mut i64,
) -> i32 {
    // SAFETY: both versions take the same two caller-owned buffers.
    match unsafe { conest_notification_tail_v2(rows, count, state) } {
        2 => 0,
        result => result,
    }
}

/// 1 for an exact tail, 2 to continue an unresolved tie, 0 to use the
/// mixed timeline comparator, -1 for invalid input.
///
/// # Safety
/// Caller provides 3 * count initialized words and a separate, exclusive
/// initialized NOTICE_STATE-word buffer for this synchronous invocation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_notification_tail_v2(
    rows: *const i64,
    count: usize,
    state: *mut i64,
) -> i32 {
    use conest_core::conversation::{NOTICE_BATCH, NOTICE_STATE, NoticeWindow, notice_window};
    if rows.is_null()
        || state.is_null()
        || !rows.is_aligned()
        || !state.is_aligned()
        || !(1..=NOTICE_BATCH).contains(&count)
    {
        return -1;
    }
    // SAFETY: count and alignment checked above, caller supplies initialized words.
    let rows = unsafe { std::slice::from_raw_parts(rows.cast::<[i64; 3]>(), count) };
    // SAFETY: exclusive fixed-size state buffer guaranteed by caller.
    let summary = unsafe { &mut *state.cast::<[i64; NOTICE_STATE]>() };
    match notice_window(rows, summary) {
        Some(NoticeWindow::Mixed) => 0,
        Some(NoticeWindow::Exact) => 1,
        Some(NoticeWindow::Tied) => 2,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_group_projection_v1(
    version: i64,
    current_version: i64,
    verified_lamport: i64,
    claim: i64,
    flags: u8,
) -> i32 {
    use conest_core::conversation::{GroupCopy, GroupProjection::*};
    if flags & !15 != 0 || claim < -1 {
        return -1;
    }
    let copy = GroupCopy {
        version,
        current_version,
        verified_lamport,
        claim: (claim >= 0).then_some(claim),
        known: flags & 1 != 0,
        has_order: flags & 2 != 0,
        conflict: flags & 4 != 0,
        deleted: flags & 8 != 0,
    };
    match copy.projection() {
        Reject => 0,
        Acknowledge => 1,
        AttachOrder => 2,
        Append => 3,
        AppendOrdered => 4,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_compose_v1(stage: u8, flags: u16) -> i32 {
    use conest_core::conversation::{Compose::*, compose};
    match compose(stage, flags) {
        Some(Ignore) => 0,
        Some(Reject) => 1,
        Some(Save) => 2,
        Some(Hold) => 3,
        Some(Send) => 4,
        Some(Retry) => 5,
        Some(Cancel) => 6,
        Some(CancelFile) => 7,
        Some(NotPending) => 8,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_notification_action_v1(
    kind: u8,
    flags: u16,
    queued: u8,
    preview: u8,
) -> i32 {
    use conest_core::conversation::{NoticeAction::*, notice_action};
    match notice_action(kind, flags, queued, preview) {
        Some(Ignore) => 0,
        Some(Queue) => 1,
        Some(Mark) => 2,
        Some(Reply) => 3,
        Some(Answer) => 4,
        Some(Decline) => 5,
        Some(FailedHidden) => 6,
        Some(FailedSender) => 7,
        Some(FailedFull) => 8,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_attachment_preview_v1(flags: u8, bytes: i64) -> i32 {
    conest_core::conversation::attached_preview(flags, bytes).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_preview_request_v1(
    flags: u8,
    age: i64,
    failed: i64,
    outstanding: u32,
) -> i32 {
    conest_core::conversation::preview_request(flags, age, failed, outstanding)
        .map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_receipt_scope_v1(length: i64, flags: u8) -> i32 {
    conest_core::conversation::receipt_scope(length, flags).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_route_trace_v1(
    mark: u8,
    observed: u8,
    bytes: i64,
    received: i64,
) -> i32 {
    conest_core::conversation::route_trace(mark, observed, bytes, received).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_overlap_cost_v1(
    flags: u8,
    batches: u32,
    copies: u32,
    held: u32,
    units: u32,
) -> u32 {
    conest_core::conversation::overlap_cost(flags, batches, copies, held, units).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_ingress_v1(tags: u64, len: u8) -> i64 {
    conest_core::conversation::ingress_run(tags, len).unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_inbound_v1(protocol: i64, age_micros: i64, flags: u32) -> u8 {
    use conest_core::conversation::Inbound::*;
    match conest_core::conversation::inbound(protocol, age_micros, flags) {
        Drop => 0,
        Lobby => 1,
        Link => 2,
        Exchange => 3,
        Pair => 4,
        Session => 5,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_call_v1(action: u8, flags: u16, age_micros: i64) -> u8 {
    use conest_core::conversation::CallPlan::*;
    match conest_core::conversation::call_plan(action, flags, age_micros) {
        Ignore => 0,
        Send => 1,
        Disabled => 2,
        NoMedia => 3,
        Refresh => 4,
        Busy => 5,
        Receive => 6,
        Answer => 7,
        Finish => 8,
        Acknowledge => 9,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_batch_v1(flags: u16) -> i32 {
    conest_core::conversation::batch_actions(flags).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_save_v1(
    event: u8,
    flags: u8,
    ticket: u64,
    published: u64,
    failed: u64,
) -> i32 {
    use conest_core::conversation::SaveAction::*;
    match conest_core::conversation::save_action(event, flags, ticket, published, failed) {
        Some(Retired) => 0,
        Some(Join) => 1,
        Some(Schedule) => 2,
        Some(Write) => 3,
        Some(Drain) => 4,
        Some(Wait) => 5,
        Some(Publish) => 6,
        Some(Retry) => 7,
        None => -1,
    }
}
