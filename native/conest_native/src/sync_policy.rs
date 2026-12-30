//! Scalar-only own-device planning. No buffers or state retained.
use conest_core::sync_policy::{Decision, Resources, Scope, Speed};

fn code(decision: Decision) -> i32 {
    use Decision::*;
    match decision {
        Steady => 0,
        Fast => 1,
        Paused => 2,
        Cold => 3,
        LowBattery => 4,
        Saver => 5,
        UnconfirmedFast => 6,
        MeteredFast => 7,
        MeteredFile => 8,
    }
}

/// Three traffic decisions, each in a nibble. Bits 0..1 hold the speed.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_resources_v1(flags: u32) -> i32 {
    if flags >= 512 {
        return -1;
    }
    let speed = match flags & 3 {
        0 => Speed::Steady,
        1 => Speed::Fast,
        2 => Speed::Paused,
        _ => return -1,
    };
    let plan = Resources {
        speed,
        confirmed: flags & 4 != 0,
        cold: flags & 8 != 0,
        foreground: flags & 16 != 0,
        charging: flags & 32 != 0,
        metered: flags & 64 != 0,
        battery_low: flags & 128 != 0,
        saver: flags & 256 != 0,
    }
    .plan();
    code(plan.live) | code(plan.history) << 4 | code(plan.file) << 8
}

fn decode(input: i64) -> Option<Scope> {
    let bytes = input.to_le_bytes();
    if input >> 48 != 0
        || !bytes[..6]
            .iter()
            .all(|v| matches!(v, 0 | 7 | 30 | 90 | 255))
    {
        return None;
    }
    Some(Scope(std::array::from_fn(|i| bytes[i])))
}

/// Days per category, in increasing byte offsets. No implicit grant on errors.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_scope_v1(mine: i64, theirs: i64) -> i64 {
    let (Some(a), Some(b)) = (decode(mine), decode(theirs)) else {
        return -1;
    };
    let mut result = [0u8; 8];
    result[..6].copy_from_slice(&a.intersect(b).0);
    i64::from_le_bytes(result)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_consent_v1(
    previous_us: i64,
    wall_us: i64,
    elapsed_us: i64,
    window_us: i64,
) -> i64 {
    i64::from(conest_core::sync_policy::fast_confirmed(
        previous_us,
        wall_us,
        elapsed_us,
        window_us,
    ))
}

#[test]
fn fast_consent_requires_both_clocks_and_prior_progress() {
    use conest_sync_consent_v1 as active;
    assert_eq!(active(0, 1, 2, 3), 1);
    assert_eq!(active(2, 1, 2, 3), 0);
    assert_eq!(active(0, 1, 3, 3), 0);
    assert_eq!(active(0, 3, 1, 3), 0);
    assert_eq!(active(0, 0, 0, 0), 0);
    assert_eq!(active(-1, 0, 0, 1), 0);
}

/// Low six bits identify changed categories. The next six identify
/// expansions to display for consent. Bit 12 authorizes publication.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_categories_v1(old: i64, new: i64, days: i64, flags: i64) -> i64 {
    let (Some(before), Some(next), Ok(days), 0..=3) =
        (decode(old), decode(new), u8::try_from(days), flags)
    else {
        return -1;
    };
    let Some(edit) = before.edit_categories(next, days, flags & 1 != 0, flags & 2 != 0) else {
        return -1;
    };
    i64::from(edit.changed) | i64::from(edit.expanded) << 6 | i64::from(edit.allowed) << 12
}

#[test]
fn category_edits_reject_unknown_flags_and_noncanonical_days() {
    let edit = conest_sync_categories_v1;
    assert_eq!(edit(7, 0, 7, 0), 4097);
    assert_eq!(edit(7, 0x0700, 7, 0), 131);
    assert_eq!(edit(7, 0x0700, 7, 2), 4227);
    assert_eq!(edit(0, 255 << 32, 7, 2), -1);
    assert_eq!(edit(0, 255 << 32, 7, 3), 5136);
    assert_eq!(edit(0, 1, 7, 2), -1);
    assert_eq!(edit(7, 7, 7, 4), -1);
    assert_eq!(edit(7, 7, 263, 0), -1);
}

/// Bits 0..2 identify Saved, media and implicit legacy preferences.
/// Bits 3..4 choose live, history or manual admission. Ages are relative.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_file_scope_v1(
    limits: i64,
    flags: i64,
    descriptor_us: i64,
    message_us: i64,
) -> i64 {
    use conest_core::sync_policy::FileRequest;
    let (Some(scope), Ok(file), Ok(message)) = (
        decode(limits),
        u64::try_from(descriptor_us),
        u64::try_from(message_us),
    ) else {
        return -1;
    };
    let request = match flags >> 3 {
        0 => FileRequest::Live,
        1 => FileRequest::History,
        2 => FileRequest::Manual,
        _ => return -1,
    };
    i64::from(scope.file_allowed(
        request,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
        file,
        message,
    ))
}

#[test]
fn file_scope_rejects_bad_flags_and_unrepresentable_ages() {
    let select = conest_sync_file_scope_v1;
    let limits = 0xff0000000700;
    assert_eq!(select(limits, 3, 0, 0), 1);
    assert_eq!(select(limits, 11, 0, 604_800_000_000), 0);
    assert_eq!(select(limits, 17, i64::MAX, 0), 1);
    assert_eq!(select(limits, 16, 0, 0), 0);
    assert_eq!(select(1, 0, 0, 0), -1);
    for invalid in [-1, 24, 256, i64::MAX] {
        assert_eq!(select(limits, invalid, 0, 0), -1);
    }
    assert_eq!(select(limits, 3, -1, 0), -1);
    assert_eq!(select(limits, 3, 0, -1), -1);
}

/// Relative queue in microseconds. A wait bound of -1 returns the most
/// recent reservation. -1 as a result refuses work without changing state.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_pace_v1(busy: i64, bytes: i64, rate: i64, max_wait: i64) -> i64 {
    use conest_core::sync_policy::Pace;
    if busy < 0 || bytes <= 0 || rate <= 0 || max_wait < -1 {
        return -1;
    }
    let step = if max_wait == -1 {
        Pace::Refund
    } else {
        Pace::Reserve {
            max_wait: max_wait as u64,
        }
    };
    step.remaining(busy as u64, bytes as u64, rate as u64)
        .map_or(-1, |remaining| remaining as i64)
}

/// Live identity, file equality and sharing checks are local facts.
/// No message identifier, file digest or key crosses the ABI.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_linked_receipt_v1(event: i64, state: i64, fields: i64) -> i64 {
    use conest_core::sync_policy::{LinkedReceipt, LinkedRow};
    let event = match event {
        0 => LinkedReceipt::Announce,
        1 => LinkedReceipt::Delivered,
        2 => LinkedReceipt::Read,
        _ => return -1,
    };
    if !(0..=6).contains(&state) || !(0..=511).contains(&fields) {
        return -1;
    }
    LinkedRow {
        outbound: fields & 1 != 0,
        deleted: fields & 2 != 0,
        exact: fields & 4 != 0,
        completion: fields & 8 != 0,
        local_origin: fields & 16 != 0,
        sibling_origin: fields & 32 != 0,
        recipient: fields & 64 != 0,
        shared: fields & 128 != 0,
        transferring: fields & 256 != 0,
    }
    .receipt(event, state as u8) as i64
}

#[test]
fn linked_receipts_require_typed_events_states_and_evidence() {
    let plan = conest_sync_linked_receipt_v1;
    assert_eq!(plan(0, 3, 93), 1);
    assert_eq!(plan(2, 2, 237), 4);
    assert_eq!(plan(2, 2, 237 | 256), 0);
    assert_eq!(plan(1, 0, 5), 2);
    assert_eq!(plan(2, 0, 5), 3);
    for invalid in [-1, 512, i64::MAX] {
        assert_eq!(plan(invalid, 0, 5), -1);
        assert_eq!(plan(2, invalid, 5), -1);
        assert_eq!(plan(2, 0, invalid), -1);
    }
    assert_eq!(plan(3, 0, 5), -1);
    assert_eq!(plan(2, 7, 5), -1);
}

/// Bits 0..2 identify key fields (chat, item, target). Bit 3 allows
/// replacement by key. Bits 4..5 preserve controls ahead of file hints
/// and messages ahead of controls. No IDs cross this boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_queue_slot_v1(kind: i64, fields: i64, single: i64) -> i64 {
    use conest_core::sync_policy::{QueueOperation::*, QueuePriority};
    if !(0..=7).contains(&fields) || !(0..=1).contains(&single) {
        return -1;
    }
    let operation = match kind {
        0 => Control,
        1 => Sent,
        2 => Received,
        3 => Seen,
        4 => FileInventory,
        5 => FileQuery,
        6 => ContactPull,
        7 => ContactPage,
        8 => Read,
        9 => GroupState,
        10 => Digest,
        11 => Reach,
        12 => Settings,
        13 => State,
        14 => GroupMessage,
        _ => return -1,
    };
    let slot = operation.slot(fields as u8, single == 1);
    let rank = match slot.priority {
        QueuePriority::Hint => 0,
        QueuePriority::Control => 16,
        QueuePriority::Message => 32,
    };
    rank | slot.key.map_or(0, |key| 8 | i64::from(key))
}

#[test]
fn slot_needs_a_complete_single_event() {
    let slot = conest_sync_queue_slot_v1;
    assert_eq!(slot(4, 2, 1), 10);
    assert_eq!(slot(5, 0, 1), 0);
    assert_eq!(slot(6, 4, 1), 28);
    assert_eq!(slot(12, 0, 1), 24);
    assert_eq!(slot(14, 3, 1), 27);
    for kind in 0..15 {
        assert_eq!(slot(kind, 7, 0), 32);
    }
    assert_eq!(slot(15, 0, 1), -1);
    assert_eq!(slot(3, 8, 1), -1);
    assert_eq!(slot(0, 0, 2), -1);
}

const QUEUE_BATCH: u32 = 1024;

/// # Safety
/// The caller lends exclusive access to count aligned triples of u64
/// values. Each triple is a priority, relative time and queue ordinal.
/// On success the returned prefix contains the rows to retire. Rows are
/// partitioned in place. No data or pointers survive the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_sync_queue_retire_v1(
    rows: *mut [u64; 3],
    count: u32,
    capacity: u32,
) -> i32 {
    if rows.is_null()
        || !rows.is_aligned()
        || !(1..=QUEUE_BATCH).contains(&count)
        || !(1..=QUEUE_BATCH).contains(&capacity)
    {
        return -1;
    }
    let rows = unsafe { std::slice::from_raw_parts_mut(rows, count as usize) };
    conest_core::sync_policy::retire_queue(rows, capacity as usize).map_or(-1, |n| n as i32)
}

/// # Safety
/// The caller lends count aligned u32 lengths, newest first. For an empty
/// queue the pointer is ignored. No pointers survive the call. A negative
/// answer rejects admission without evicting any queued message.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_sync_queue_received_v1(
    lengths: *const u32,
    count: u32,
    incoming: u32,
    capacity: u32,
    characters: u32,
    replay: u32,
) -> i32 {
    if count > QUEUE_BATCH || capacity > QUEUE_BATCH || replay > 1 {
        return -1;
    }
    let rows = if count == 0 {
        &[]
    } else {
        if lengths.is_null() || !lengths.is_aligned() {
            return -1;
        }
        unsafe { std::slice::from_raw_parts(lengths, count as usize) }
    };
    conest_core::sync_policy::keep_received(rows, incoming, capacity, characters, replay == 1)
        .map_or(-1, |n| n as i32)
}

#[test]
fn received_queue_lends_only_bounded_lengths() {
    let lengths = [2, 4, 1, 1];
    let ptr = lengths.as_ptr();
    let plan = conest_sync_queue_received_v1;
    for (input, count, limit) in [
        (std::ptr::null(), 1, 1),
        (ptr, 1025, 200),
        (ptr, 4, 0),
        (ptr, 4, 1025),
    ] {
        assert_eq!(unsafe { plan(input, count, 1, limit, 10, 0) }, -1);
    }
    assert_eq!(unsafe { plan(std::ptr::null(), 0, 1, 1, 10, 0) }, 0);
    assert_eq!(unsafe { plan(ptr, 4, 1, 5, 6, 0) }, 1);
    assert_eq!(unsafe { plan(ptr, 4, 1, 5, 7, 0) }, 2);
    assert_eq!(unsafe { plan(ptr, 4, 1, 5, 7, 1) }, -1);
    assert_eq!(unsafe { plan(ptr, 4, 1, 5, 9, 1) }, 4);
    assert_eq!(unsafe { plan(ptr, 4, 1, 5, 9, 2) }, -1);
}

#[test]
fn retirement_selects_only_candidates_and_rejects_bad_frames() {
    let mut rows = [[2, 0, 0], [0, 10, 1], [0, 5, 2], [0, 5, 3]];
    let ptr = rows.as_mut_ptr();
    let plan = conest_sync_queue_retire_v1;
    for (input, count, limit) in [
        (std::ptr::null_mut(), 1, 1),
        (ptr, 0, 4),
        (ptr, 1025, 500),
        (ptr, 4, 0),
        (ptr, 4, 1025),
    ] {
        assert_eq!(unsafe { plan(input, count, limit) }, -1);
    }
    assert_eq!(unsafe { plan(ptr, 4, 4) }, 1);
    assert_eq!(rows[0], [0, 5, 2]);
    rows[3][0] = 3;
    assert_eq!(unsafe { plan(rows.as_mut_ptr(), 4, 2) }, -1);
}

/// Bits 0..1 select traffic, 2..3 are hold policies, 4..5 select resume,
/// 6 marks expiry and the remaining bits give the retry delay in seconds.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_queue_v1(kind: i64, age_us: i64, attempts: i64) -> i64 {
    use conest_core::sync_policy::{Event, Resume, Traffic};
    let event = match kind {
        0 => Event::Unknown,
        1 => Event::Control,
        2 => Event::HistoryRequest,
        3 => Event::HistoryPage,
        4 => Event::Digest,
        5 => Event::HistoryWait,
        6 => Event::FileInventory,
        7 => Event::FileQuery,
        8 => Event::GroupMessage,
        9 => Event::TelegramMessage,
        _ => return -1,
    };
    let Ok(attempts) = u64::try_from(attempts) else {
        return -1;
    };
    let plan = event.outbox(age_us, attempts);
    let traffic = match plan.traffic {
        Traffic::Live => 0,
        Traffic::History => 1,
        Traffic::File => 2,
    };
    let resume = match plan.resume {
        Resume::Keep => 0,
        Resume::Renew => 1,
        Resume::Discard => 2,
    };
    traffic
        | i64::from(plan.drop_paused) << 2
        | i64::from(plan.drop_unconfirmed) << 3
        | resume << 4
        | i64::from(plan.expired) << 6
        | i64::from(plan.retry_seconds) << 7
}

#[cfg(test)]
mod tests {
    use super::{conest_sync_resources_v1 as plan, conest_sync_scope_v1 as scope};
    #[test]
    fn queue_round_trips_delays_and_distinguishes_invalid_events() {
        use super::conest_sync_queue_v1 as queue;
        assert_eq!(queue(3, 0, 0), (5 << 7) | 13);
        assert_eq!(queue(5, 0, 31), (30 << 7) | 32);
        assert_eq!(queue(6, i64::MAX, i64::MAX), (1800 << 7) | 94);
        assert_eq!(queue(1, i64::MIN, 2), 15 << 7);
        assert_eq!(queue(1, 0, -1), -1);
        assert_eq!(queue(10, 0, 0), -1);
        assert_eq!(queue(-1, 0, 0), -1);
    }

    #[test]
    fn bounded_pacing_and_refund_codes() {
        use super::conest_sync_pace_v1 as step;
        assert_eq!(step(7, 1, 262_144, 7), 11);
        assert_eq!(step(11, 1, 262_144, 7), -1);
        assert_eq!(step(11, 1, 262_144, -1), 7);
        assert_eq!(step(1, 1, 262_144, -1), 0);
        assert_eq!(step(1, 1, 262_144, -2), -1);
        assert_eq!(step(-1, 1, 1, 1), -1);
        assert_eq!(step(0, -1, 1, 1), -1);
        assert_eq!(step(0, 1, -1, 1), -1);
        assert_eq!(step(0, i64::MAX, 1, 0), -1);
    }

    #[test]
    fn stable_decision_codes_and_invalid_inputs() {
        assert_eq!(plan(0), 0);
        assert_eq!(plan(1), 0x661);
        assert_eq!(plan(2), 0x222);
        assert_eq!(plan(5), 0x111);
        assert_eq!(plan(69), 0x871);
        assert_eq!(plan(8), 0x330);
        assert_eq!(plan(128), 0x440);
        assert_eq!(plan(256), 0x550);
        for invalid in [3, 511, 512, u32::MAX] {
            assert_eq!(plan(invalid), -1);
        }
        let a = 0xff00_ff07_001e;
        let b = 0x00ff_ffff_5a07;
        assert_eq!(scope(a, b), 0x0000_ff07_0007);
        for invalid in [-1, 1, 0xfe00, 1 << 48] {
            assert_eq!(scope(a, invalid), -1);
            assert_eq!(scope(invalid, a), -1);
        }
    }
}

/// 0..4 select explicit two-bit amounts or a preset and return six limit
/// bytes plus the chosen day window. 5 plans a history settings change.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_preferences_v1(
    command: i64,
    packed: i64,
    days: i64,
    flags: i64,
) -> i64 {
    use conest_core::sync_policy::{Edit, Preferences};
    if command == 5 {
        let Some(limits) = decode(packed) else {
            return -1;
        };
        if !(0..8).contains(&flags) {
            return -1;
        }
        let Some(plan) = limits.edit_history(flags & 4 != 0, days, flags & 1 != 0, flags & 2 != 0)
        else {
            return 0;
        };
        let action = match plan.action {
            Edit::Unchanged => 1,
            Edit::Narrow => 2,
            Edit::Confirm => 3,
            Edit::Expand => 4,
        };
        return action | i64::from(plan.pending_all) << 3 | i64::from(plan.pending_days) << 8;
    }
    if flags != 0 || packed >> 12 != 0 || (command != 0 && packed != 0) {
        return -1;
    }
    let pref = match command {
        0 => Preferences::Explicit(std::array::from_fn(|i| ((packed >> (2 * i)) & 3) as u8)),
        1 => Preferences::Full,
        2 => Preferences::ContactsOnly,
        3 => Preferences::Independent,
        4 => Preferences::Legacy,
        _ => return -1,
    };
    let Some((scope, window)) = pref.normalize(days) else {
        return -1;
    };
    let mut result = [0u8; 8];
    result[..6].copy_from_slice(&scope.0);
    result[6] = window;
    i64::from_le_bytes(result)
}

#[test]
fn preference_wire_commands_keep_day_limits_and_confirmation_separate() {
    let prefs = conest_sync_preferences_v1;
    assert_eq!(prefs(0, 3, 7, 0), -1);
    assert_eq!(prefs(1, 1, 7, 0), -1);
    assert_eq!(prefs(4, 0, 30, 0), 0x1effffff00001e);
    assert_eq!(prefs(5, 0xffffff00001e, 7, 5), 0x70a);
    assert_eq!(prefs(5, 0x07ffff000007, 30, 4), 0x703);
    assert_eq!(prefs(5, 0, 30, 7), 0);
    assert_eq!(prefs(5, 1, 7, 7), -1);
    assert_eq!(prefs(5, 0, 30, 8), -1);
}

/// Bits 0..1 specify restore, schedule or finish. Higher bits carry only
/// predicates observed by the caller at that stage. No path or key crosses
/// the boundary. All counters are exact, including an omitted legacy tally.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_file_recovery_v1(
    flags: i64,
    size: i64,
    bytes: i64,
    total: i64,
    received: i64,
) -> i64 {
    use conest_core::sync_policy::FileRecovery;
    let bit = |mask| flags & mask != 0;
    let step = match flags & 3 {
        0 if flags & !15 == 0 => {
            FileRecovery::restore(size, bytes, total, received, bit(4), bit(8))
        }
        1 if flags & !127 == 0 && (size | bytes | total | received) == 0 => {
            FileRecovery::schedule(bit(4), bit(8), bit(16), bit(32), bit(64))
        }
        2 if flags & !31 == 0 && (total | received) == 0 => {
            FileRecovery::finish(size, bytes, bit(4), bit(8), bit(16))
        }
        _ => return -1,
    };
    match step {
        FileRecovery::Partial => 0,
        FileRecovery::Verify => 1,
        FileRecovery::Hold => 2,
        FileRecovery::Queue => 3,
        FileRecovery::Restart => 4,
        FileRecovery::Promote => 5,
        FileRecovery::Publish => 6,
    }
}

#[test]
fn file_recovery_distinguishes_stale_callbacks_from_corruption() {
    use conest_sync_file_recovery_v1 as step;
    assert_eq!(step(12, 72, 0, 3, 2), 0);
    assert_eq!(step(12, 72, 0, 3, 3), 1);
    assert_eq!(step(4, 72, 72, 3, 3), 4);
    assert_eq!(step(85, 0, 0, 0, 0), 2);
    assert_eq!(step(117, 0, 0, 0, 0), 3);
    assert_eq!(step(18, 72, 72, 0, 0), 2);
    assert_eq!(step(22, 72, 71, 0, 0), 4);
    assert_eq!(step(22, 72, 72, 0, 0), 5);
    assert_eq!(step(30, 72, 72, 0, 0), 6);
    for args in [(32, 0), (1, 1), (2, 1), (3, 0), (-1, 0), (i64::MAX, 0)] {
        assert_eq!(step(args.0, 0, 0, args.1, 0), -1);
    }
}
