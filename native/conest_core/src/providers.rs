//! Bounds for one authenticated provider offer. The transport owner still
//! checks the live account, recipient, policy and the exact operation lease.
//! Nothing here can establish delivery or authority to delete an object.

const MAX_SEALED_BYTES: u64 = 4 * 1024 * 1024;
const MAX_IN_FLIGHT: u64 = 8;
const MAX_ATTEMPT_MS: u64 = 60_000;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RelayDispatch {
    Stop,
    WaitForChange,
    Initial,
    Stalled,
    Wait(u64),
}

/// Decide when to leave a relay copy after the initial grace period.
/// A tail block may arrive first, so use the number of distinct blocks
/// served, never the largest index. This cannot establish delivery.
pub fn relay_dispatch(
    total: u64,
    served: u64,
    blocked: bool,
    idle_ms: u64,
    stall_ms: u64,
) -> RelayDispatch {
    if total > 16_384 || served >= total {
        RelayDispatch::Stop
    } else if blocked {
        RelayDispatch::WaitForChange
    } else if served == 0 {
        RelayDispatch::Initial
    } else if idle_ms >= stall_ms {
        RelayDispatch::Stalled
    } else {
        RelayDispatch::Wait(stall_ms - idle_ms)
    }
}

#[cfg(test)]
mod dispatch_tests {
    use super::{RelayDispatch::*, relay_dispatch as dispatch};

    #[test]
    fn finished_invalid_and_paused_transfers_do_not_arm_timers() {
        for (total, served) in [(0, 0), (1, 1), (12, 13), (16_385, 0)] {
            for blocked in [false, true] {
                assert_eq!(dispatch(total, served, blocked, 1, 0), Stop);
            }
        }
        for served in [0, 1, 16_383] {
            assert_eq!(dispatch(16_384, served, true, u64::MAX, 1), WaitForChange);
        }
    }

    #[test]
    fn a_partial_window_measures_time_since_service() {
        assert_eq!(dispatch(4, 0, false, 0, 60_000), Initial);
        assert_eq!(dispatch(4, 1, false, 0, 60_000), Wait(60_000));
        assert_eq!(dispatch(4, 1, false, 59_999, 60_000), Wait(1));
        assert_eq!(dispatch(4, 3, false, 60_000, 60_000), Stalled);
        assert_eq!(dispatch(4, 3, false, u64::MAX, 0), Stalled);
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Window {
    pub pieces: u8,
    pub timeout_ms: u32,
}

/// Plan once per offer using the largest sealed piece. Bound the total
/// response buffers across all providers, including overlapping hedges.
/// The caller may impose a tighter limit (for example one paced IMAP read).
pub fn plan(sealed_bytes: u64, remaining_ms: u64, available_slots: u64) -> Option<Window> {
    if sealed_bytes == 0
        || sealed_bytes > MAX_SEALED_BYTES
        || remaining_ms == 0
        || available_slots == 0
    {
        return None;
    }
    let pieces = available_slots
        .min(MAX_IN_FLIGHT)
        .min(MAX_SEALED_BYTES / sealed_bytes);
    Some(Window {
        pieces: pieces as u8,
        timeout_ms: remaining_ms.min(MAX_ATTEMPT_MS) as u32,
    })
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Submission {
    /// An encrypted relay PUT with a stable content address and read secret.
    ContentAddressed,
    /// An earlier submission may have reached a non-idempotent destination.
    Uncertain,
    /// A handoff is already known. Wait for the recipient's separate receipt.
    Accepted,
}

impl Submission {
    /// The initial attempt counts toward the limit. No action here implies
    /// that an expired, withdrawn or completed offer can be retried.
    pub fn retry_ms(self, attempts: u64, base_ms: u64) -> Option<u64> {
        if self != Self::ContentAddressed || !(1..5).contains(&attempts) {
            return None;
        }
        Some(base_ms.saturating_mul(1 << (attempts - 1)).min(600_000))
    }
}

/// Evidence for one exact submission under one account. The logical
/// object outlives a re-signed descriptor. Only the exact original can
/// own a handoff, even when both descriptors have the same object name.
#[derive(Clone, Copy, Debug, Default)]
pub struct Claim {
    pub exact: bool,
    pub related: bool,
    pub accepted: bool,
    pub scoped: bool,
    pub owner_matches: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClaimEvent {
    Inspect,
    Reserve,
    Acknowledge,
}

/// Stable command results. No result can confirm end-to-end file delivery.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
pub enum ClaimAction {
    Blocked = 0,
    Available = 1,
    Uncertain = 2,
    Accepted = 3,
    OtherBinding = 4,
    AppendClaim = 5,
    AppendAcceptance = 6,
}

impl Claim {
    pub fn decide(self, free: u64, event: ClaimEvent) -> ClaimAction {
        use ClaimAction::*;
        if (self.owner_matches && (!self.scoped || !self.exact))
            || (self.accepted && (!self.exact || !self.related))
        {
            return Blocked;
        }
        if !self.exact {
            if self.related {
                return OtherBinding;
            }
            return match event {
                ClaimEvent::Inspect => Available,
                ClaimEvent::Reserve if free >= (if self.scoped { 3 } else { 2 }) => AppendClaim,
                _ => Blocked,
            };
        }
        if self.scoped && !self.owner_matches {
            return OtherBinding;
        }
        if self.accepted {
            return Accepted;
        }
        match event {
            ClaimEvent::Acknowledge if self.related && free > 0 => AppendAcceptance,
            ClaimEvent::Acknowledge => Blocked,
            _ => Uncertain,
        }
    }
}

#[cfg(test)]
mod claim_tests {
    use super::{Claim, ClaimAction::*, ClaimEvent::*};

    #[test]
    fn exact_legacy_and_renewed_claims_prevent_another_submission() {
        let old = Claim {
            exact: true,
            ..Claim::default()
        };
        let renewed = Claim {
            related: true,
            ..Claim::default()
        };
        for event in [Reserve, Inspect] {
            assert_eq!(old.decide(9, event), Uncertain);
            assert_eq!(renewed.decide(9, event), OtherBinding);
        }
        assert_eq!(old.decide(9, Acknowledge), Blocked);
        assert_eq!(renewed.decide(9, Acknowledge), OtherBinding);
    }

    #[test]
    fn a_new_reservation_fits_all_proofs_or_writes_nothing() {
        let unscoped = Claim::default();
        let scoped = Claim {
            scoped: true,
            ..unscoped
        };
        assert_eq!(unscoped.decide(1, Reserve), Blocked);
        assert_eq!(unscoped.decide(2, Reserve), AppendClaim);
        assert_eq!(scoped.decide(2, Reserve), Blocked);
        assert_eq!(scoped.decide(3, Reserve), AppendClaim);
        assert_eq!(scoped.decide(0, Inspect), Available);
        assert_eq!(scoped.decide(3, Acknowledge), Blocked);
    }

    #[test]
    fn acceptance_cannot_cross_the_owning_pairing_or_replace_a_missing_claim() {
        let exact = Claim {
            exact: true,
            related: true,
            scoped: true,
            ..Claim::default()
        };
        assert_eq!(exact.decide(1, Acknowledge), OtherBinding);
        let owner = Claim {
            owner_matches: true,
            ..exact
        };
        assert_eq!(owner.decide(1, Acknowledge), AppendAcceptance);
        assert_eq!(owner.decide(0, Acknowledge), Blocked);
        assert_eq!(owner.decide(1, Inspect), Uncertain);
        let issued = Claim {
            accepted: true,
            ..owner
        };
        for event in [Inspect, Reserve, Acknowledge] {
            assert_eq!(issued.decide(0, event), Accepted);
            assert_eq!(
                Claim {
                    owner_matches: false,
                    ..issued
                }
                .decide(1, event),
                OtherBinding
            );
            assert_eq!(
                Claim {
                    exact: false,
                    ..issued
                }
                .decide(1, event),
                Blocked
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_empty_oversize_or_expired_work() {
        assert_eq!(plan(0, 100, 8), None);
        assert_eq!(plan(MAX_SEALED_BYTES + 1, 100, 8), None);
        assert_eq!(plan(u64::MAX, 100, 8), None);
        assert_eq!(plan(128, 0, 8), None);
        assert_eq!(plan(128, 100, 0), None);
    }

    #[test]
    fn the_live_window_accounts_for_sealed_bytes_and_expiry() {
        assert_eq!(
            plan(131_072 + 16, 90_000, 10),
            Some(Window {
                pieces: 8,
                timeout_ms: 60_000
            })
        );
        assert_eq!(
            plan(1_048_576 + 16, 10_000, 10),
            Some(Window {
                pieces: 3,
                timeout_ms: 10_000
            })
        );
        assert_eq!(plan(MAX_SEALED_BYTES, 1, u64::MAX).unwrap().pieces, 1);
        assert_eq!(plan(1, u64::MAX, 1).unwrap().pieces, 1);
        for bytes in (1..=MAX_SEALED_BYTES).step_by(1013) {
            let Window { pieces, .. } = plan(bytes, u64::MAX, u64::MAX).unwrap();
            assert!((1..=8).contains(&pieces));
            assert!(u64::from(pieces) * bytes <= MAX_SEALED_BYTES);
        }
    }

    #[test]
    fn only_a_content_addressed_submission_can_be_replayed() {
        for attempt in 0..=6 {
            for state in [Submission::Uncertain, Submission::Accepted] {
                assert_eq!(state.retry_ms(attempt, 60_000), None);
            }
        }
        let blob = Submission::ContentAddressed;
        assert_eq!(blob.retry_ms(0, 1000), None);
        assert_eq!(blob.retry_ms(1, 60_000), Some(60_000));
        assert_eq!(blob.retry_ms(2, 60_000), Some(120_000));
        assert_eq!(blob.retry_ms(3, 60_000), Some(240_000));
        assert_eq!(blob.retry_ms(4, 60_000), Some(480_000));
        assert_eq!(blob.retry_ms(4, u64::MAX), Some(600_000));
        assert_eq!(blob.retry_ms(5, 0), None);
        assert_eq!(blob.retry_ms(u64::MAX, 1000), None);
    }
}
