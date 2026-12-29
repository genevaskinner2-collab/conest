use conest_core::scheduled::{Message, Payload, Recovery, Transfer, resolve};

/// No pointers or identifiers. Unknown tags must never authorize cleanup.
#[unsafe(no_mangle)]
pub extern "C" fn conest_scheduled_recovery_v1(payload: u32, message: u32, transfer: u32) -> i32 {
    let payload = match payload {
        0 => Payload::Text,
        1 => Payload::Direct,
        2 => Payload::Saved,
        3 => Payload::Group,
        _ => return -1,
    };
    let message = match message {
        0 => Message::Absent,
        1 => Message::Text,
        2 => Message::Attachment,
        3 => Message::DeliveredAttachment,
        4 => Message::Manifest,
        5 => Message::Stopped,
        6 => Message::Conflict,
        _ => return -1,
    };
    let transfer = match transfer {
        0 => Transfer::Absent,
        1 => Transfer::Preparing,
        2 => Transfer::Queued,
        3 => Transfer::Stopped,
        4 => Transfer::Conflict,
        _ => return -1,
    };
    match resolve(payload, message, transfer) {
        Recovery::Waiting => 0,
        Recovery::RestartPreparation => 1,
        Recovery::Committed => 2,
        Recovery::Blocked => 3,
    }
}

#[cfg(test)]
mod tests {
    use super::conest_scheduled_recovery_v1 as plan;

    #[test]
    fn schedule_abi_accepts_only_known_evidence() {
        assert_eq!(plan(2, 0, 0), 0);
        assert_eq!(plan(1, 2, 1), 1);
        assert_eq!(plan(2, 3, 0), 2);
        assert_eq!(plan(1, 2, 3), 3);
        assert_eq!(plan(4, 0, 0), -1);
        assert_eq!(plan(0, 7, 0), -1);
        assert_eq!(plan(0, 0, 5), -1);
        assert_eq!(plan(u32::MAX, 1, 0), -1);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_scheduled_action_v1(phase: u8, event: u8, flags: u8) -> i32 {
    use conest_core::scheduled::{Decision as D, Event as E, Phase as P, decide};
    const PHASES: [P; 5] = [P::Waiting, P::Sending, P::Sent, P::Canceled, P::Blocked];
    const EVENTS: [E; 8] = [
        E::Edit,
        E::Cancel,
        E::Manual,
        E::Automatic,
        E::Complete,
        E::Fail,
        E::Suspend,
        E::Cleanup,
    ];
    let (Some(&stage), Some(&event)) = (
        PHASES.get(usize::from(phase)),
        EVENTS.get(usize::from(event)),
    ) else {
        return -1;
    };
    if flags >= 8 {
        return -1;
    }
    match decide(stage, event, flags & 1 != 0, flags & 2 != 0, flags & 4 != 0) {
        D::Skip => 0,
        D::Locked => 1,
        D::Edit => 2,
        D::Cancel => 3,
        D::Dispatch => 4,
        D::Sent => 5,
        D::Block => 6,
        D::Defer => 7,
        D::Cleanup => 8,
        D::Canceled => 9,
    }
}

/// Return the earliest UTC deadline or i64::MAX if none. Discard the
/// whole batch on i64::MIN.
///
/// # Safety
/// Caller owns 2 * count consecutive initialized i64 values throughout.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_scheduled_window_v1(rows: *mut i64, count: usize, now: i64) -> i64 {
    use conest_core::scheduled::{WINDOW_LIMIT, window};
    if rows.is_null() || !rows.is_aligned() || !(1..=WINDOW_LIMIT).contains(&count) {
        return i64::MIN;
    }
    // SAFETY: count and alignment checked above, caller owns both words per row.
    let rows = unsafe { std::slice::from_raw_parts_mut(rows.cast::<[i64; 2]>(), count) };
    window(rows, now).unwrap_or(i64::MIN)
}

#[test]
fn rejects_unknown_actions_and_unbounded_sweeps() {
    assert_eq!(conest_scheduled_action_v1(0, 3, 6), 4);
    assert_eq!(conest_scheduled_action_v1(5, 3, 6), -1);
    assert_eq!(conest_scheduled_action_v1(0, 8, 6), -1);
    assert_eq!(conest_scheduled_action_v1(0, 3, 8), -1);
    let mut pair = [0i64; 2];
    // SAFETY: the oversize count is rejected before slicing.
    unsafe {
        assert_eq!(
            conest_scheduled_window_v1(pair.as_mut_ptr(), 513, 0),
            i64::MIN
        );
        assert_eq!(conest_scheduled_window_v1(pair.as_mut_ptr(), 1, 0), 0);
    }
    assert_eq!(pair[0], 1);
}
