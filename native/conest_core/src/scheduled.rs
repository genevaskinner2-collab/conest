//! A schedule is committed by the outbox, the local Saved cache or the
//! signed group journal. The controller supplies only evidence belonging
//! to the original conversation, local author and operation.

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Payload {
    Text,
    Direct,
    Saved,
    Group,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Message {
    Absent,
    Text,
    Attachment,
    DeliveredAttachment,
    Manifest,
    Stopped,
    Conflict,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Transfer {
    Absent,
    Preparing,
    Queued,
    Stopped,
    Conflict,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Recovery {
    Waiting,
    RestartPreparation,
    Committed,
    Blocked,
}

pub fn resolve(payload: Payload, message: Message, transfer: Transfer) -> Recovery {
    use Recovery::*;
    match (payload, message, transfer) {
        (_, Message::Absent, Transfer::Absent) => Waiting,
        // A provisional bubble predates hashing. It may be rebuilt from
        // the staged source only with evidence of a matching preparation.
        (Payload::Direct, Message::Attachment, Transfer::Preparing) => RestartPreparation,
        (Payload::Direct, Message::Attachment | Message::DeliveredAttachment, Transfer::Queued)
        | (Payload::Saved, Message::DeliveredAttachment, Transfer::Absent)
        | (Payload::Group, Message::Manifest, Transfer::Absent)
        | (Payload::Text, Message::Text, Transfer::Absent) => Committed,
        // Contradictory or canceled work needs an explicit user decision.
        // Never consume the staged copy or restart it on a timer.
        _ => Blocked,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_matching_outbox_or_committed_local_copy_retires_the_schedule() {
        use Recovery::*;
        assert_eq!(
            resolve(Payload::Text, Message::Text, Transfer::Absent),
            Committed
        );
        assert_eq!(
            resolve(Payload::Group, Message::Manifest, Transfer::Absent),
            Committed
        );
        for state in [Message::Attachment, Message::DeliveredAttachment] {
            assert_eq!(resolve(Payload::Direct, state, Transfer::Queued), Committed);
            assert_eq!(resolve(Payload::Direct, state, Transfer::Absent), Blocked);
            assert_eq!(resolve(Payload::Saved, state, Transfer::Queued), Blocked);
        }
        assert_eq!(
            resolve(
                Payload::Saved,
                Message::DeliveredAttachment,
                Transfer::Absent
            ),
            Committed
        );
        assert_eq!(
            resolve(Payload::Saved, Message::Attachment, Transfer::Absent),
            Blocked
        );
        assert_eq!(
            resolve(Payload::Direct, Message::Attachment, Transfer::Preparing),
            RestartPreparation
        );
    }

    #[test]
    fn cancellation_and_conflicts_override_partial_or_complete_handoffs() {
        for payload in [
            Payload::Text,
            Payload::Direct,
            Payload::Saved,
            Payload::Group,
        ] {
            assert_eq!(
                resolve(payload, Message::Absent, Transfer::Absent),
                Recovery::Waiting
            );
            for message in [
                Message::Absent,
                Message::Text,
                Message::Attachment,
                Message::DeliveredAttachment,
                Message::Manifest,
                Message::Stopped,
                Message::Conflict,
            ] {
                for transfer in [
                    Transfer::Absent,
                    Transfer::Preparing,
                    Transfer::Queued,
                    Transfer::Stopped,
                    Transfer::Conflict,
                ] {
                    if matches!(message, Message::Conflict | Message::Stopped)
                        || matches!(transfer, Transfer::Conflict | Transfer::Stopped)
                    {
                        assert_eq!(resolve(payload, message, transfer), Recovery::Blocked);
                    }
                }
            }
        }
    }
}

/// Action admission, independent of encrypted staging and network transport.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Phase {
    Waiting,
    Sending,
    Sent,
    Canceled,
    Blocked,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Event {
    Edit,
    Cancel,
    Manual,
    Automatic,
    Complete,
    Fail,
    Suspend,
    Cleanup,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Decision {
    Skip,
    Locked,
    Edit,
    Cancel,
    Dispatch,
    Sent,
    Block,
    Defer,
    Cleanup,
    Canceled,
}

/// Busy means that a mutation or a handoff owns the row. Only that owner
/// may report completion, failure or suspension of an in-progress dispatch.
pub fn decide(phase: Phase, event: Event, busy: bool, active: bool, due: bool) -> Decision {
    use Decision as D;
    use Event as E;
    use Phase::*;
    match event {
        E::Edit | E::Cancel if busy || phase == Sending => D::Locked,
        E::Edit if matches!(phase, Waiting | Blocked) => D::Edit,
        E::Edit => D::Locked,
        E::Cancel if phase != Sent => D::Cancel,
        E::Manual if phase == Canceled => D::Canceled,
        E::Manual if active && !busy && matches!(phase, Waiting | Blocked) => D::Dispatch,
        E::Automatic if active && !busy && phase == Waiting && due => D::Dispatch,
        E::Complete if busy && phase == Sending => D::Sent,
        E::Fail if busy && phase == Sending => D::Block,
        E::Suspend if busy && phase == Sending => D::Defer,
        E::Cleanup if matches!(phase, Sent | Canceled) => D::Cleanup,
        _ => D::Skip,
    }
}

pub const WINDOW_LIMIT: usize = 512;
pub const NO_WAKE: i64 = i64::MAX;
const DATE_LIMIT: i64 = 8_640_000_000_000_000_000;

/// Fold one contiguous batch. Descriptors are state and an optional busy
/// bit followed by UTC microseconds. The descriptor becomes a due bit.
/// All rows in one sweep use the same local clock observation.
pub fn window(rows: &mut [[i64; 2]], now: i64) -> Option<i64> {
    if rows.len() > WINDOW_LIMIT || !(-DATE_LIMIT..=DATE_LIMIT).contains(&now) {
        return None;
    }
    let mut next = NO_WAKE;
    for [status, scheduled] in rows {
        if !(0..=12).contains(status)
            || (*status & 7) > 4
            || !(-DATE_LIMIT..=DATE_LIMIT).contains(scheduled)
        {
            return None;
        }
        let waiting = *status == 0;
        if waiting {
            next = next.min(*scheduled);
        }
        *status = i64::from(waiting && *scheduled <= now);
    }
    Some(next)
}

#[cfg(test)]
mod action_tests {
    use super::*;
    #[test]
    fn only_a_waiting_entry_can_wake_or_send_automatically() {
        let mut rows = [[0, 9], [0, 10], [0, 17], [4, 3], [3, 0], [8, 1], [1, 0]];
        assert_eq!(window(&mut rows, 10), Some(9));
        assert_eq!(rows.map(|r| r[0]), [1, 1, 0, 0, 0, 0, 0]);
        assert_eq!(window(&mut [[2, 0], [12, 3]], 4), Some(NO_WAKE));
        assert_eq!(window(&mut [[5, 0]], 4), None);
        assert_eq!(window(&mut [[0, 0]; WINDOW_LIMIT + 1], 0), None);
    }
    #[test]
    fn dispatch_and_edit_require_distinct_exclusive_turns() {
        use Decision as D;
        use Event as E;
        use Phase::*;
        for phase in [Waiting, Sending, Sent, Canceled, Blocked] {
            for event in [E::Automatic, E::Manual] {
                assert_ne!(decide(phase, event, true, true, true), D::Dispatch);
                assert_ne!(decide(phase, event, false, false, true), D::Dispatch);
            }
            assert_eq!(
                decide(phase, E::Automatic, false, true, true) == D::Dispatch,
                phase == Waiting
            );
            assert_eq!(decide(phase, E::Complete, false, true, true), D::Skip);
            assert_eq!(
                decide(phase, E::Cleanup, false, true, false) == D::Cleanup,
                matches!(phase, Sent | Canceled)
            );
            assert_eq!(decide(phase, E::Edit, true, true, false), D::Locked);
        }
        assert_eq!(decide(Blocked, E::Manual, false, true, false), D::Dispatch);
        assert_eq!(decide(Sending, E::Suspend, true, false, true), D::Defer);
        assert_eq!(decide(Sending, E::Complete, true, false, true), D::Sent);
        assert_eq!(decide(Sent, E::Fail, true, true, false), D::Skip);
    }
}
