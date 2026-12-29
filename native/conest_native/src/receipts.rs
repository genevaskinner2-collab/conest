use conest_core::receipts::{Ready, Selection};

/// One synchronous selection per envelope. Both masks use all 64 bits.
/// -1 means malformed input, 0 means idle. The low two bits select the
/// lane (1 urgent, 2 read, 3 ordinary), the rest give the count.
#[unsafe(no_mangle)]
pub extern "C" fn conest_receipt_next_v1(
    deliveries: i64,
    reads: i64,
    urgent: i64,
    covered: i64,
    batched: i64,
    limit: i64,
) -> i64 {
    let (Ok(deliveries), Ok(reads), Ok(limit)) = (
        u32::try_from(deliveries),
        u32::try_from(reads),
        u32::try_from(limit),
    ) else {
        return -1;
    };
    if !(0..=1).contains(&batched) {
        return -1;
    }
    let ready = Ready {
        deliveries,
        reads,
        urgent: urgent as u64,
        covered: covered as u64,
    };
    match ready.next(batched == 1, limit) {
        None => -1,
        Some(Selection::Idle) => 0,
        Some(Selection::Urgent(n)) => (i64::from(n) << 2) | 1,
        Some(Selection::Read) => 6,
        Some(Selection::Delivered(n)) => (i64::from(n) << 2) | 3,
    }
}

/// All time arguments are in microseconds. A negative wait may occur on a
/// clock correction. Invalid policy inputs return -1 without dispatching.
#[unsafe(no_mangle)]
pub extern "C" fn conest_receipt_retry_v1(
    kind: u8,
    attempts: i64,
    waited: i64,
    delay: i64,
    flags: u8,
) -> i32 {
    use conest_core::receipts::{Kind, Retry, RetryEntry};
    if flags >= 16 {
        return -1;
    }
    let kind = match kind {
        0 => Kind::Receipt,
        1 => Kind::Control,
        2 => Kind::Completion,
        3 => Kind::Sync,
        _ => return -1,
    };
    let entry = RetryEntry {
        kind,
        attempts,
        waited,
        delay,
        force: flags & 1 != 0,
        expired: flags & 2 != 0,
        held: flags & 4 != 0,
        resting: flags & 8 != 0,
    };
    match entry.plan() {
        Some(Retry::Hold) => 0,
        Some(Retry::Discard) => 1,
        Some(Retry::Wait) => 2,
        Some(Retry::Schedule) => 3,
        Some(Retry::DispatchCompletion) => 4,
        Some(Retry::Send) => 5,
        Some(Retry::Rest) => 6,
        None => -1,
    }
}

/// Lower three bits request refund, recovery and wake-up respectively.
/// The remaining bits specify the peer's new rest period in microseconds.
#[unsafe(no_mangle)]
pub extern "C" fn conest_receipt_settle_v1(
    result: u8,
    flags: u8,
    retry_us: i64,
    maximum_us: i64,
) -> i64 {
    if flags >= 4 {
        return -1;
    }
    let Some(state) =
        conest_core::receipts::settle(result, flags & 1 != 0, flags & 2 != 0, retry_us, maximum_us)
    else {
        return -1;
    };
    (state.rest_us << 3)
        | i64::from(state.restore)
        | (i64::from(state.recover) << 1)
        | (i64::from(state.wake) << 2)
}

#[cfg(test)]
mod tests {
    #[test]
    fn retry_rejects_malformed_values_and_preserves_forced_rest() {
        use super::conest_receipt_retry_v1 as plan;
        assert_eq!(plan(0, 0, -1, 10, 0), 2);
        assert_eq!(plan(0, 0, -1, 10, 9), 6);
        assert_eq!(plan(0, -1, 0, 0, 0), -1);
        assert_eq!(plan(0, 1, 0, 0, 16), -1);
        assert_eq!(plan(3, 300, 0, 0, 6), 1);
    }

    use super::conest_receipt_next_v1 as select;

    #[test]
    fn preserves_the_high_urgent_slot_and_checks_scalars() {
        assert_eq!(select(64, 63, -1, i64::MAX, 1, 32), 5);
        assert_eq!(select(64, 64, -1, -1, 1, 32), 6);
        assert_eq!(select(80, 0, 0, 0, 1, 100), 323);
        assert_eq!(select(4, 0, 0, 0, 0, 32), 7);
        assert_eq!(select(0, 0, 0, 0, 0, 32), 0);
        assert_eq!(select(-1, 0, 0, 0, 0, 32), -1);
        assert_eq!(select(3, -1, 0, 0, 0, 32), -1);
        assert_eq!(select(3, 0, 0, 0, 2, 32), -1);
        assert_eq!(select(3, 0, 0, 0, 0, 1 << 32), -1);
        assert_eq!(select(3, 0, 0, 0, 1, 0), -1);
    }
}

/// Query a delivery (mode 0), or insert one read and return the new count
/// (mode 1). Clocks are signed microseconds, including dates before epoch.
///
/// # Safety
/// `pairs` must point to an exclusive, initialized array of READ_LIMIT
/// consecutive pairs of signed i64 values for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_read_through_v1(
    pairs: *mut i64,
    count: u8,
    created: i64,
    receipt: i64,
    mode: u8,
) -> i32 {
    use conest_core::receipts::{READ_LIMIT, ReadPoint, read_covers, record_read};
    let used = usize::from(count);
    if pairs.is_null() || !pairs.is_aligned() || used > READ_LIMIT || mode > 1 {
        return -1;
    }
    // SAFETY: null, alignment and bounds checked above. The caller owns all slots.
    let rows = unsafe { &mut *pairs.cast::<[ReadPoint; READ_LIMIT]>() };
    if mode == 0 {
        return i32::from(read_covers(&rows[..used], [created, receipt]));
    }
    record_read(rows, used, [created, receipt]).map_or(-1, |n| n as i32)
}

#[test]
fn read_boundary_rejects_bad_counts_and_preserves_crossed_reads() {
    let mut rows = [0i64; 16];
    let ptr = rows.as_mut_ptr();
    // SAFETY: the live array covers every slot and the null case is rejected.
    unsafe {
        assert_eq!(conest_read_through_v1(ptr, 9, 0, 0, 1), -1);
        assert_eq!(conest_read_through_v1(ptr, 0, 0, 0, 2), -1);
        assert_eq!(conest_read_through_v1(std::ptr::null_mut(), 0, 0, 0, 1), -1);
        assert_eq!(conest_read_through_v1(ptr, 0, 5, 9, 1), 1);
        assert_eq!(conest_read_through_v1(ptr, 1, 9, 5, 1), 2);
        assert_eq!(conest_read_through_v1(ptr, 2, 8, 8, 0), 0);
        assert_eq!(conest_read_through_v1(ptr, 2, 4, 9, 0), 1);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_text_retry_v1(
    state: u8,
    attempts: i64,
    elapsed_us: i64,
    flags: u8,
) -> i32 {
    use conest_core::receipts::{TextRetry, text_retry};
    if flags & !3 != 0 {
        return -1;
    }
    match text_retry(state, attempts, elapsed_us, flags & 1 != 0, flags & 2 != 0) {
        Some(TextRetry::Hold) => 0,
        Some(TextRetry::Send) => 1,
        Some(TextRetry::Assist) => 2,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_duplicate_receipt_v1(elapsed_us: i64, timers: i64, flags: u8) -> i32 {
    use conest_core::receipts::{DuplicateArrival, DuplicateReceipt};
    if flags & !31 != 0 || !(0..=256).contains(&timers) {
        return -1;
    }
    let arrival = DuplicateArrival {
        last_us: (flags & 1 != 0).then_some(elapsed_us),
        unreported: flags & 2 != 0,
        new_copy: flags & 4 != 0,
        pending: flags & 8 != 0,
        saver: flags & 16 != 0,
        timers: timers as u16,
    };
    match arrival.plan() {
        Some(DuplicateReceipt::Hold) => 0,
        Some(DuplicateReceipt::Send) => 1,
        Some(DuplicateReceipt::Pending) => 2,
        Some(DuplicateReceipt::Defer) => 3,
        Some(DuplicateReceipt::Saver) => 4,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_membership_retry_v1(
    queued: i64,
    live: i64,
    attempts: i64,
    elapsed_us: i64,
    flags: u8,
) -> i32 {
    use conest_core::receipts::{MembershipAction, MembershipTicket};
    if live < -1 || flags & !31 != 0 {
        return -1;
    }
    let entry = MembershipTicket {
        queued_version: queued,
        live_version: (live >= 0).then_some(live),
        attempts,
        elapsed_us,
        active: flags & 1 != 0,
        departing: flags & 2 != 0,
        pinned: flags & 4 != 0,
        blocked: flags & 8 != 0,
        force: flags & 16 != 0,
    };
    match entry.plan() {
        Some(MembershipAction::Hold) => 0,
        Some(MembershipAction::Retire) => 1,
        Some(MembershipAction::Current) => 2,
        Some(MembershipAction::SignedDeparture) => 3,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_membership_change_v1(previous: i64, incoming: i64, flags: u8) -> i32 {
    if previous < -1 || flags & !3 != 0 {
        return -1;
    }
    i32::from(conest_core::receipts::membership_change(
        (previous >= 0).then_some(previous),
        incoming,
        flags & 1 != 0,
        flags & 2 != 0,
    ))
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_group_access_v1(flags: u8) -> i32 {
    use conest_core::receipts::{GroupAccess, GroupView};
    let group = GroupView {
        hidden: flags & 1 != 0,
        dissolved: flags & 2 != 0,
        removed: flags & 4 != 0,
        active: flags & 8 != 0,
        account: flags & 16 != 0,
        gateway_member: flags & 32 != 0,
        gateway_linked: flags & 64 != 0,
        newer_membership: flags & 128 != 0,
    };
    match group.access() {
        GroupAccess::Hidden => 0,
        GroupAccess::History => 1,
        GroupAccess::Member => 2,
        GroupAccess::Gateway => 3,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_parked_admission_v1(
    bytes: i64,
    age_us: i64,
    replays: i64,
    sender_bytes: i64,
    total_bytes: i64,
) -> i32 {
    use conest_core::receipts::{ParkedAction, parked_action};
    match parked_action(bytes, age_us, replays, sender_bytes, total_bytes) {
        Some(ParkedAction::Retain) => 0,
        Some(ParkedAction::Retire) => 1,
        Some(ParkedAction::SenderFull) => 2,
        Some(ParkedAction::QueueFull) => 3,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_group_leave_ticket_v1(flags: u8, current: i64, claimed: i64) -> i32 {
    i32::from(conest_core::receipts::group_departure(
        flags, current, claimed,
    ))
}
