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
