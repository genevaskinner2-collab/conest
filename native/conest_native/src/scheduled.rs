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
