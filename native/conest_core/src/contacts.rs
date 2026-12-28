//! Merge policy for authenticated own-device contact proposals. The caller
//! validates the wire and supplies a classification against the same snapshot
//! used for the eventual commit. No action grants verification or changes keys.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Local {
    Protected,
    Vacant,
    SameSource,
    IncomingPreferred,
    CurrentPreferred,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Action {
    Keep,
    Propose,
    Revise,
    Withdraw,
    Remember,
}

// Withdrawals are scoped to one (account, device, key pair) fingerprint.
// They win over simultaneous proposals, never over a local decision.
// Among sibling proposals with identical keys the lower stable source id
// owns the label. Sequential changes by that source use one live ticket.
pub fn reconcile(local: Local, removal: bool, capacity: bool) -> Action {
    use Action::*;
    use Local::*;
    match (local, removal) {
        (Protected, _) => Keep,
        (Vacant, true) => Remember,
        (Vacant, false) if capacity => Propose,
        (Vacant, false) => Keep,
        (_, true) => Withdraw,
        (CurrentPreferred, false) => Keep,
        (SameSource | IncomingPreferred, false) => Revise,
    }
}

/// Reserve space once per page. Never depend on withdrawals in the same
/// page to make room for an addition.
pub struct Page {
    remaining: u16,
}

impl Page {
    pub fn new(available: u16) -> Option<Self> {
        (available <= 4096).then_some(Self {
            remaining: available,
        })
    }

    pub fn next_action(&mut self, local: Local, removal: bool) -> Action {
        let action = reconcile(local, removal, self.remaining > 0);
        if action == Action::Propose {
            self.remaining -= 1;
        }
        action
    }
}

/// One turn on an authenticated peer's durable contact cursor. Requests
/// and replies have independent debits. A pulled page is usable only
/// during the request window, including after a restart.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Turn {
    Pull,
    Serve,
    Accept,
    Retry,
}

const WINDOW_MS: i64 = 5 * 60 * 60 * 1000;
const CONTACTS: u16 = 4096;
const PAGE: u16 = 20;

/// A clock correction cannot reopen a ticket before its issue time, or
/// refund consumption. Only a genuinely absent debit is immediately due.
pub fn cursor(
    turn: Turn,
    now: i64,
    debit: Option<i64>,
    received: Option<i64>,
    offset: u16,
    mutations: bool,
) -> Option<u16> {
    if now < 0
        || debit.is_some_and(|at| at < 0 || at > now)
        || received.is_some_and(|at| at < 0 || at > now)
        || offset >= CONTACTS * 2
        || !offset.is_multiple_of(PAGE)
    {
        return None;
    }
    let due = |at: Option<i64>| at.is_none_or(|at| now - at >= WINDOW_MS);
    let allowed = match turn {
        Turn::Pull => due(debit) && due(received),
        Turn::Serve => due(debit),
        Turn::Accept => !due(debit) && due(received),
        Turn::Retry => !due(debit),
    };
    if !allowed {
        return None;
    }
    if !mutations && offset >= CONTACTS {
        // After a downgrade the peer has no removal section. Only a new
        // locally initiated pull may rewind the cursor.
        return (turn == Turn::Pull).then_some(0);
    }
    Some(offset)
}

#[cfg(test)]
mod tests {
    use super::*;
    use Action::*;
    use Local::*;

    #[test]
    fn protected_local_state_is_terminal() {
        for available in [true, false] {
            for remove in [true, false] {
                assert_eq!(reconcile(Protected, remove, available), Keep);
            }
        }
        assert_eq!(reconcile(Vacant, false, false), Keep);
        assert_eq!(reconcile(Vacant, false, true), Propose);
    }

    #[test]
    fn removals_converge_before_or_after_addition() {
        for available in [true, false] {
            assert_eq!(reconcile(Vacant, true, available), Remember);
            for local in [SameSource, IncomingPreferred, CurrentPreferred] {
                assert_eq!(reconcile(local, true, available), Withdraw);
            }
        }
    }

    #[test]
    fn equal_identity_concurrent_labels_have_one_winner() {
        assert_eq!(reconcile(CurrentPreferred, false, true), Keep);
        assert_eq!(reconcile(IncomingPreferred, false, false), Revise);
        assert_eq!(reconcile(SameSource, false, false), Revise);
    }

    #[test]
    fn ticket_expires_at_the_exact_restart_boundary() {
        for now in [99, 100, 99 + WINDOW_MS, 100 + WINDOW_MS] {
            for turn in [Turn::Accept, Turn::Retry] {
                assert_eq!(
                    cursor(turn, now, Some(100), None, 20, false),
                    (100..100 + WINDOW_MS).contains(&now).then_some(20)
                );
                assert_eq!(cursor(turn, now, None, None, 20, false), None);
            }
            for turn in [Turn::Pull, Turn::Serve] {
                assert_eq!(
                    cursor(turn, now, Some(100), None, 0, true),
                    (now >= 100 + WINDOW_MS).then_some(0)
                );
            }
        }
        assert_eq!(cursor(Turn::Pull, 100, None, Some(50), 0, true), None);
        assert_eq!(cursor(Turn::Accept, 100, Some(90), Some(80), 0, true), None);
        assert_eq!(cursor(Turn::Accept, 100, Some(90), None, 0, true), Some(0));
        assert_eq!(cursor(Turn::Serve, 0, None, None, 0, false), Some(0));
    }

    #[test]
    fn only_a_new_pull_can_rewind_a_removed_section() {
        for offset in [4100, 8180] {
            assert_eq!(cursor(Turn::Pull, 0, None, None, offset, false), Some(0));
            assert_eq!(cursor(Turn::Serve, 0, None, None, offset, false), None);
            assert_eq!(cursor(Turn::Retry, 0, Some(0), None, offset, false), None);
            assert_eq!(cursor(Turn::Accept, 0, Some(0), None, offset, false), None);
            assert_eq!(
                cursor(Turn::Serve, 0, None, None, offset, true),
                Some(offset)
            );
        }
        for offset in [1, 21, 4096, 8192, 8200, u16::MAX] {
            assert_eq!(cursor(Turn::Pull, 0, None, None, offset, true), None);
        }
        assert_eq!(cursor(Turn::Pull, i64::MAX, Some(-5), None, 0, true), None);
        assert_eq!(cursor(Turn::Pull, -1, None, None, 0, true), None);
    }
}

// Negotiated only on authenticated exchanges between account siblings.
// These are local bits, never wire values or persisted enum ordinals.
const REPAIR: u8 = 1;
const MUTATIONS: u8 = 2;
const TAGGED_HISTORY: u8 = 4;
const ALL_PROTOCOLS: u8 = REPAIR | MUTATIONS | TAGGED_HISTORY;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ProtocolUpdate {
    pub accepted: u8,
    pub retire_repair: bool,
    pub retire_history: bool,
}

/// Resolve a structured capability advertisement against the last committed
/// profile. Out-of-order profiles have no effect on sibling negotiation.
/// At equal time prefer withdrawals, independently of arrival order.
pub fn protocols(prior: u8, offered: u8, order: std::cmp::Ordering) -> Option<ProtocolUpdate> {
    use std::cmp::Ordering;
    if (prior | offered) & !ALL_PROTOCOLS != 0 {
        return None;
    }
    let mut accepted = match order {
        Ordering::Less => prior,
        Ordering::Equal => prior & offered,
        Ordering::Greater => offered,
    };
    if accepted & REPAIR == 0 {
        accepted &= !MUTATIONS;
    }
    let lost = prior & !accepted;
    Some(ProtocolUpdate {
        accepted,
        retire_repair: lost & (REPAIR | MUTATIONS) != 0,
        retire_history: lost & TAGGED_HISTORY != 0,
    })
}

#[cfg(test)]
mod protocol_tests {
    use super::*;
    use std::cmp::Ordering::{Equal, Greater, Less};

    #[test]
    fn stale_or_tied_profiles_never_restore_permission() {
        for a in 0..=ALL_PROTOCOLS {
            for b in 0..=ALL_PROTOCOLS {
                let alone = protocols(0, a, Greater).unwrap().accepted;
                let tied = protocols(a, b, Equal).unwrap();
                assert_eq!(tied.accepted, protocols(b, a, Equal).unwrap().accepted);
                assert_eq!(tied.accepted & !alone, 0);
                assert_eq!(protocols(a, b, Less).unwrap().accepted, alone);
                assert_eq!(
                    protocols(a, b, Greater).unwrap().accepted,
                    protocols(0, b, Greater).unwrap().accepted
                );
                assert!(tied.accepted & MUTATIONS == 0 || tied.accepted & REPAIR != 0);
            }
        }
        assert!(protocols(8, 0, Greater).is_none());
        assert!(protocols(0, 8, Less).is_none());
    }

    #[test]
    fn withdrawing_one_protocol_retires_only_its_work() {
        for (next, repair, history) in [
            (0, true, true),
            (REPAIR, true, true),
            (TAGGED_HISTORY, true, false),
            (REPAIR | MUTATIONS, false, true),
            (ALL_PROTOCOLS, false, false),
        ] {
            let update = protocols(ALL_PROTOCOLS, next, Greater).unwrap();
            assert_eq!(update.retire_repair, repair);
            assert_eq!(update.retire_history, history);
        }
    }
}

/// A link grant has account authority. Pairing decisions belong to the
/// individual installation. Only a matching live pair can replace a chat.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LinkAction {
    KeepLocal,
    Import,
    Conflict,
    Merge,
    Replace,
}

#[derive(Clone, Copy, Debug)]
pub struct LinkContact {
    pub granted: bool,
    pub removed: bool,
    pub known: bool,
    pub protected: bool,
    pub same_identity: bool,
    pub replace: bool,
}

impl LinkContact {
    pub fn resolve(self) -> LinkAction {
        use LinkAction::*;
        if !self.granted || self.removed || self.protected {
            KeepLocal
        } else if !self.known {
            Import
        } else if !self.same_identity {
            Conflict
        } else if self.replace {
            Replace
        } else {
            Merge
        }
    }
}

#[cfg(test)]
mod link_tests {
    use super::{LinkAction::*, LinkContact};

    #[test]
    fn replacement_never_undoes_a_device_decision() {
        for replace in [false, true] {
            let pair = LinkContact {
                granted: true,
                removed: false,
                known: true,
                protected: false,
                same_identity: true,
                replace,
            };
            assert_eq!(pair.resolve(), if replace { Replace } else { Merge });
            assert_eq!(
                LinkContact {
                    same_identity: false,
                    ..pair
                }
                .resolve(),
                Conflict
            );
            for known in [true, false] {
                let local = LinkContact { known, ..pair };
                assert_eq!(
                    LinkContact {
                        removed: true,
                        ..local
                    }
                    .resolve(),
                    KeepLocal
                );
                assert_eq!(
                    LinkContact {
                        protected: true,
                        ..local
                    }
                    .resolve(),
                    KeepLocal
                );
                assert_eq!(
                    LinkContact {
                        granted: false,
                        ..local
                    }
                    .resolve(),
                    KeepLocal
                );
                if !known {
                    assert_eq!(local.resolve(), Import);
                }
            }
        }
    }
}

/// Disposition of one encrypted inbox entry. Only the local decision that
/// promotes the exact draft can seal a replay. A contact already present
/// in a restored or synchronized address book conveys no such decision.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Review {
    Unavailable,
    Pending,
    Approving,
    Active,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Binding {
    Legacy,
    Draft,
    Approved,
    Mismatch,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum HeldAction {
    Discard,
    Hold,
    Seal,
    Replay,
}

pub fn held_action(review: Review, binding: Binding, received_ms: i64, now_ms: i64) -> HeldAction {
    use Binding::{Approved, Draft, Legacy};
    use HeldAction::{Discard, Hold, Replay, Seal};
    use Review::{Active, Approving, Pending};

    const LIFETIME_MS: i64 = 7 * 24 * 60 * 60 * 1000;
    if received_ms < 0 || received_ms > now_ms || now_ms - received_ms >= LIFETIME_MS {
        return Discard;
    }
    match (review, binding) {
        (Pending, Legacy | Draft) => Hold,
        (Approving, Legacy | Draft) => Seal,
        (Active, Approved) => Replay,
        _ => Discard,
    }
}

#[cfg(test)]
mod quarantine_tests {
    use super::{Binding::*, HeldAction::*, Review::*, held_action};

    #[test]
    fn only_a_local_promotion_can_release_a_held_copy() {
        for binding in [Legacy, Draft] {
            assert_eq!(held_action(Pending, binding, 100, 100), Hold);
            assert_eq!(held_action(Approving, binding, 100, 100), Seal);
            assert_eq!(held_action(Active, binding, 100, 100), Discard);
        }
        for state in [Unavailable, Pending, Approving, Active] {
            assert_eq!(held_action(state, Mismatch, 100, 100), Discard);
            assert_eq!(
                held_action(state, Approved, 100, 100),
                if state == Active { Replay } else { Discard }
            );
        }
    }

    #[test]
    fn lifetime_cannot_be_extended_by_restart_or_a_clock_rollback() {
        let week = 604_800_000;
        for (state, binding) in [(Pending, Draft), (Approving, Legacy), (Active, Approved)] {
            for (at, now) in [(0, week), (100, 99), (-1, 0), (i64::MIN, i64::MAX)] {
                assert_eq!(held_action(state, binding, at, now), Discard);
            }
            assert_ne!(held_action(state, binding, 1, week), Discard);
        }
    }
}

/// A pending contact may displace only a pending copy. In particular a
/// burst from one sender cannot retire an approved copy from another sender
/// during the interval between a durable decision and replay.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InboxSpace {
    Append,
    ReplaceSender,
    ReplacePending,
    Defer,
}

pub fn inbox_space(
    total: usize,
    sender: usize,
    pending: usize,
    sender_pending: usize,
) -> Option<InboxSpace> {
    use InboxSpace::*;
    if total > 256
        || sender > 64
        || sender > total
        || pending > total
        || sender_pending > sender.min(pending)
        || pending - sender_pending > total - sender
    {
        return None;
    }
    Some(if sender == 64 {
        if sender_pending > 0 {
            ReplaceSender
        } else {
            Defer
        }
    } else if total == 256 {
        if pending > 0 { ReplacePending } else { Defer }
    } else {
        Append
    })
}

#[cfg(test)]
mod capacity_tests {
    use super::{InboxSpace::*, inbox_space};

    #[test]
    fn only_pending_rows_may_be_replaced() {
        assert_eq!(inbox_space(255, 63, 0, 0), Some(Append));
        assert_eq!(inbox_space(256, 63, 0, 0), Some(Defer));
        assert_eq!(inbox_space(256, 63, 1, 0), Some(ReplacePending));
        assert_eq!(inbox_space(256, 64, 1, 0), Some(Defer));
        assert_eq!(inbox_space(256, 64, 1, 1), Some(ReplaceSender));
        assert_eq!(inbox_space(64, 64, 64, 64), Some(ReplaceSender));
        assert_eq!(inbox_space(64, 64, 0, 0), Some(Defer));
    }

    #[test]
    fn inconsistent_counters_never_authorize_an_eviction() {
        for (total, sender, pending, own) in [
            (257, 0, 0, 0),
            (65, 65, 0, 0),
            (1, 2, 1, 0),
            (1, 1, 2, 1),
            (1, 1, 1, 2),
            (1, 1, 1, 0),
            (0, 0, 0, usize::MAX),
        ] {
            assert_eq!(inbox_space(total, sender, pending, own), None);
        }
    }
}
