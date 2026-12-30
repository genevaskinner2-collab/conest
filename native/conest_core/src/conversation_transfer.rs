//! Project one file into the transfer list and the Home badge. Facts are
//! sampled synchronously. No message bodies, IDs or file paths cross the ABI.

use crate::conversation::{CANCELED, DELIVERED, FAILED, READ};

const RECOVERING: u16 = 1;
const LIVE: u16 = 2;
const PAUSED: u16 = 4;
const FINALIZING: u16 = 8;
const PEER_VERIFYING: u16 = 16;
const AWAITING: u16 = 32;
const LOCAL: u16 = 64;
const PREPARING_BYTES: u16 = 128;
const PEER_BYTES: u16 = 256;
const RECEIVED_BYTES: u16 = 512;

/// Stable order shared with TransferPhase on the host.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Phase {
    Preparing,
    Queued,
    AwaitingApproval,
    WaitingForPeer,
    Transferring,
    Reconnecting,
    Paused,
    Verifying,
    Completed,
    Failed,
    Canceled,
    Unavailable,
}

impl Phase {
    fn counted(self) -> bool {
        !matches!(
            self,
            Self::AwaitingApproval
                | Self::Completed
                | Self::Failed
                | Self::Canceled
                | Self::Unavailable
        )
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Progress {
    Empty,
    Local,
    Session,
    Received,
    Peer,
    Preparing,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Projection {
    pub phase: Phase,
    pub progress: Progress,
    pub counted: bool,
    pub candidate: bool,
}

/// Session zero means absent, otherwise one plus the persisted state tag.
/// A session alone can rule out a badge lookup. The first matching row
/// can still override its phase after the sender receives a receipt.
pub fn project(session: u8, delivery: u8, flags: u16) -> Option<Projection> {
    use Phase::*;
    if delivery > FAILED || flags >= 1024 {
        return None;
    }
    let stored = match session {
        0 => Unavailable,
        1 => Preparing,
        2 => Queued,
        3 | 10 => WaitingForPeer,
        4 => Transferring,
        5 => Reconnecting,
        6 => Paused,
        7 => Completed,
        8 => Failed,
        9 => Canceled,
        11 => AwaitingApproval,
        _ => return None,
    };
    let delivered = matches!(delivery, DELIVERED | READ);
    let phase = if flags & RECOVERING != 0 {
        Preparing
    } else if delivered && flags & LIVE == 0 {
        Completed
    } else if flags & PAUSED != 0 {
        Paused
    } else if flags & FINALIZING != 0 || flags & PEER_VERIFYING != 0 && !delivered {
        Verifying
    } else if flags & AWAITING != 0 {
        AwaitingApproval
    } else if session != 0 {
        stored
    } else if flags & LOCAL != 0 {
        Completed
    } else {
        match delivery {
            FAILED => Failed,
            CANCELED => Canceled,
            _ => Unavailable,
        }
    };
    let progress = if flags & PREPARING_BYTES != 0 {
        Progress::Preparing
    } else if flags & PEER_BYTES != 0 {
        Progress::Peer
    } else if flags & RECEIVED_BYTES != 0 {
        Progress::Received
    } else if session != 0 {
        Progress::Session
    } else if flags & LOCAL != 0 {
        Progress::Local
    } else {
        Progress::Empty
    };
    Some(Projection {
        phase,
        progress,
        counted: phase.counted(),
        candidate: flags & LIVE != 0 || stored.counted(),
    })
}

/// A Saved copy may precede the direct chat that actually lists a file.
/// The first eligible chat emits once. Later duplicates cannot revive it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Row {
    Skip,
    Remember,
    Here,
    Saved,
}

pub fn select(flags: u8) -> Option<Row> {
    let saved = flags & 1 != 0;
    let remembered = flags & 2 != 0;
    let excluded = flags & 4 != 0;
    let emitted = flags & 8 != 0;
    if flags >= 16 {
        return None;
    }
    Some(if excluded || emitted || saved && remembered {
        Row::Skip
    } else if saved {
        Row::Remember
    } else if remembered {
        Row::Saved
    } else {
        Row::Here
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delivery_pause_and_verification_have_distinct_precedence() {
        use Phase::*;
        let phase = |session, delivery, flags| project(session, delivery, flags).unwrap().phase;
        assert_eq!(phase(8, READ, RECOVERING | PAUSED), Preparing);
        assert_eq!(phase(6, READ, 0), Completed);
        assert_eq!(phase(6, READ, LIVE | PAUSED | FINALIZING), Paused);
        assert_eq!(phase(6, READ, LIVE | FINALIZING | AWAITING), Verifying);
        assert_eq!(phase(5, READ, LIVE | PEER_VERIFYING), Reconnecting);
        assert_eq!(phase(5, 0, LIVE | PEER_VERIFYING), Verifying);
        assert_eq!(phase(6, 0, LIVE | AWAITING), AwaitingApproval);
        assert_eq!(phase(0, CANCELED, LOCAL), Completed);
        assert_eq!(phase(0, FAILED, 0), Failed);
        assert_eq!(phase(0, CANCELED, 0), Canceled);
        assert_eq!(phase(0, 0, 0), Unavailable);
        assert_eq!(project(12, 0, 0), None);
        assert_eq!(project(0, 7, 0), None);
        assert_eq!(project(0, 0, 1024), None);
    }

    #[test]
    fn only_live_or_counted_sessions_trigger_a_badge_lookup() {
        for session in 0..=11 {
            let counted = matches!(session, 1..=6 | 10);
            let pending = project(session, 0, 0).unwrap();
            assert_eq!(pending.candidate, counted);
            assert_eq!(pending.counted, counted);
            let delivered = project(session, DELIVERED, 0).unwrap();
            assert_eq!(delivered.candidate, counted);
            assert!(!delivered.counted);
            assert!(project(session, DELIVERED, LIVE).unwrap().candidate);
        }
    }

    #[test]
    fn progress_uses_presence_even_for_zero_byte_counters() {
        let source = |session, fields| project(session, 0, fields).unwrap().progress;
        assert_eq!(source(0, 0), Progress::Empty);
        assert_eq!(source(0, LOCAL), Progress::Local);
        assert_eq!(source(4, LOCAL), Progress::Session);
        let received = LOCAL | RECEIVED_BYTES;
        assert_eq!(source(4, received), Progress::Received);
        assert_eq!(source(4, received | PEER_BYTES), Progress::Peer);
        assert_eq!(
            source(4, received | PEER_BYTES | PREPARING_BYTES),
            Progress::Preparing
        );
    }

    #[test]
    fn saved_is_a_source_only_and_a_dismissal_always_wins() {
        assert_eq!(select(0), Some(Row::Here));
        assert_eq!(select(1), Some(Row::Remember));
        assert_eq!(select(2), Some(Row::Saved));
        for flags in 3..16 {
            assert_eq!(select(flags), Some(Row::Skip));
        }
        assert_eq!(select(16), None);
    }
}
