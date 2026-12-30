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

/// Local state and authenticated evidence for one incoming contact. A
/// protected identity stays local, even on a withdrawal from its author.
#[derive(Clone, Copy, Debug, Default)]
pub struct Draft {
    pub present: bool,
    pub pending: bool,
    pub archived: bool,
    pub conflicting_keys: bool,
    pub hidden: bool,
    pub trusted_key: bool,
    pub replacement: bool,
    pub verified: bool,
    pub account_device: bool,
    pub removed: bool,
    pub withdrawn: bool,
    pub invited: bool,
    pub same_identity: bool,
    pub unedited: bool,
    pub authorized: bool,
}

impl Draft {
    pub fn classify(self, source_order: std::cmp::Ordering) -> Local {
        if self.account_device || self.removed || self.withdrawn || self.invited {
            return Local::Protected;
        }
        if self.archived
            || self.conflicting_keys
            || self.hidden
            || self.trusted_key
            || self.replacement
            || self.verified
        {
            return Local::Protected;
        }
        if !self.present && !self.pending {
            return Local::Vacant;
        }
        if !self.present
            || !self.pending
            || !self.same_identity
            || !self.unedited
            || !self.authorized
        {
            return Local::Protected;
        }
        match source_order {
            std::cmp::Ordering::Equal => Local::SameSource,
            std::cmp::Ordering::Less => Local::IncomingPreferred,
            std::cmp::Ordering::Greater => Local::CurrentPreferred,
        }
    }
}

#[test]
fn competing_siblings_need_the_original_authorized_draft() {
    use std::cmp::Ordering::*;
    let vacant = Draft::default();
    let draft = Draft {
        present: true,
        pending: true,
        same_identity: true,
        unedited: true,
        authorized: true,
        ..vacant
    };
    for (order, expected) in [
        (Less, Local::IncomingPreferred),
        (Equal, Local::SameSource),
        (Greater, Local::CurrentPreferred),
    ] {
        assert_eq!(vacant.classify(order), Local::Vacant);
        assert_eq!(draft.classify(order), expected);
        for changed in [
            Draft {
                authorized: false,
                ..draft
            },
            Draft {
                same_identity: false,
                ..draft
            },
            Draft {
                unedited: false,
                ..draft
            },
            Draft {
                verified: true,
                ..draft
            },
            Draft {
                invited: true,
                ..vacant
            },
            Draft {
                account_device: true,
                ..vacant
            },
            Draft {
                removed: true,
                ..vacant
            },
            Draft {
                withdrawn: true,
                ..vacant
            },
        ] {
            assert_eq!(changed.classify(order), Local::Protected);
        }
    }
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

/// Admit withdrawals before additions, irrespective of wire order. A
/// withdrawal may replace a draft in its existing evidence slot, but it
/// never funds an addition in the same commit. A vacant row kept for lack
/// of space needs a retry, so its page cannot receive a durable receipt.
pub fn plan_page(
    rows: &[Local],
    removed: u32,
    mut room: u16,
    mut evidence: u16,
    recorded: u32,
) -> Option<[Action; PAGE as usize]> {
    if rows.len() > PAGE as usize
        || room > CONTACTS
        || evidence > CONTACTS
        || (removed | recorded) >> rows.len() != 0
    {
        return None;
    }
    let mut actions = [Action::Keep; PAGE as usize];
    for withdrawal in [true, false] {
        for (i, &local) in rows.iter().enumerate() {
            let bit = 1 << i;
            if (removed & bit != 0) != withdrawal {
                continue;
            }
            let needs_slot = local == Local::Vacant && recorded & bit == 0;
            if needs_slot && evidence == 0 {
                continue;
            }
            let action = reconcile(local, withdrawal, room > 0);
            if action == Action::Propose {
                room -= 1;
            }
            if needs_slot && action != Action::Keep {
                evidence -= 1;
            }
            actions[i] = action;
        }
    }
    Some(actions)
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

/// Live slots remain stable even when a row is private. The second section
/// counts only shareable withdrawals, never a local-only refusal. When the
/// boundary is open, look ahead by one eligible record without emitting it.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Projection {
    pub live: u16,
    pub skip: u16,
    pub take: u16,
    pub terminal: Option<bool>,
}

pub fn project(offset: u16, count: u64, mutations: bool) -> Option<Projection> {
    let limit = if mutations { CONTACTS * 2 } else { CONTACTS };
    if offset >= limit || !offset.is_multiple_of(PAGE) {
        return None;
    }
    let contacts = count.min(u64::from(CONTACTS)) as u16;
    let live = contacts.saturating_sub(offset).min(PAGE);
    let at_end = offset + PAGE >= contacts;
    if !mutations || !at_end {
        return Some(Projection {
            live,
            skip: 0,
            take: 0,
            terminal: Some(at_end),
        });
    }
    let skip = offset.saturating_sub(contacts).min(CONTACTS);
    let take = (PAGE - live).min(CONTACTS - skip);
    Some(Projection {
        live,
        skip,
        take,
        terminal: (skip + take == CONTACTS).then_some(true),
    })
}

/// The mutation protocol admits up to twice the live directory limit.
/// Spend the remaining positions only on eligible withdrawals. Empty or
/// malformed private refusals must not occupy a position or force a retry.
pub fn project_withdrawals(offset: u16, count: u64, eligible: u64) -> Option<Projection> {
    let contacts = count.min(u64::from(CONTACTS)) as u16;
    let available = eligible.min(u64::from(2 * CONTACTS - contacts)) as u16;
    let live = project(offset, count, true)?.live;
    let skip = offset.saturating_sub(contacts).min(available);
    Some(Projection {
        live,
        skip,
        take: (available - skip).min(PAGE - live),
        terminal: Some(offset + PAGE >= contacts + available),
    })
}

#[test]
fn withdrawal_pages_consume_the_remaining_negotiated_positions() {
    for count in [0, 1, 19, 20, 21, 4095, 4096, u64::MAX] {
        let live = count.min(4096);
        for eligible in [0, 1, 20, 4095, 4096, 4097, 8192, u64::MAX] {
            let removed = eligible.min(8192 - live);
            let mut seen = 0;
            let mut offset = 0;
            loop {
                let page = project_withdrawals(offset, count, eligible).unwrap();
                assert_eq!(seen, page.skip);
                seen += page.take;
                let rows = page.live + page.take;
                let end = page.terminal.unwrap();
                assert!(receipt(offset, rows, true, true, false, end, None));
                if end {
                    assert_eq!(u64::from(seen), removed);
                    assert_eq!(u64::from(offset + rows), live + removed);
                    break;
                }
                assert_eq!(rows, PAGE);
                offset += PAGE;
            }
        }
    }
    assert_eq!(project_withdrawals(19, 1, 1), None);
    assert_eq!(project_withdrawals(8200, 1, 1), None);
}

#[test]
fn contact_projection_and_receipt_share_page_boundaries() {
    for mutations in [false, true] {
        let limit = if mutations { 8192 } else { 4096 };
        for offset in (0..limit).step_by(20) {
            for count in [0, 1, 19, 20, 21, 4095, 4096, u64::MAX] {
                let plan = project(offset, count, mutations).unwrap();
                for removed in [0, 1, 19, 20, 21, 4095, 4096_u16] {
                    let available = if mutations { removed } else { 0 };
                    let total = count.min(4096) as u16 + available;
                    let rows = plan.live + available.saturating_sub(plan.skip).min(plan.take);
                    let end = plan.terminal.unwrap_or(available <= plan.skip + plan.take);
                    assert_eq!(rows, total.saturating_sub(offset).min(20));
                    assert_eq!(end, offset + 20 >= total);
                    assert!(receipt(
                        offset, rows, mutations, mutations, false, end, None
                    ));
                }
            }
        }
        assert_eq!(project(limit, 1, mutations), None);
        assert_eq!(project(19, 1, mutations), None);
    }
}

/// A live, not yet replaced ticket at offset zero proves that the first
/// pull was issued. Its durable debit can outlive the enqueue or reply.
/// A prior terminal receipt, if present, must precede that entire window.
pub fn first_wake_after_ms(now: i64, request: i64, receipt: Option<i64>) -> Option<i64> {
    if request < 0
        || request > now
        || receipt.is_some_and(|at| at < 0 || request - at < WINDOW_MS)
    {
        return None;
    }
    Some((WINDOW_MS - (now - request)).max(0))
}

#[test]
fn first_ticket_still_pays_a_full_window_before_replacement() {
    let wake = first_wake_after_ms;
    let w = WINDOW_MS;
    assert_eq!(wake(100, 100, None), Some(w));
    assert_eq!(wake(w + 99, 100, None), Some(1));
    assert_eq!(wake(w + 100, 100, None), Some(0));
    assert_eq!(wake(w, w, Some(0)), Some(w));
    assert_eq!(wake(w, w, Some(1)), None);
    assert_eq!(wake(w, w, Some(-1)), None);
    assert_eq!(wake(9, 10, None), None);
    assert_eq!(wake(i64::MAX, 10, None), Some(0));
    assert_eq!(wake(i64::MAX, 10, Some(i64::MAX)), None);
}

/// Resume a nonterminal contact page without manufacturing a first pull.
/// A committed page has a matching receipt. An interrupted subsequent pull
/// has a newer debit and must observe another complete window.
pub fn wake_after_ms(
    now: i64,
    request: i64,
    receipt: i64,
    offset: u16,
    pending: bool,
    mutations: bool,
) -> Option<i64> {
    let limit = if mutations { CONTACTS * 2 } else { CONTACTS };
    if request < 0
        || receipt < 0
        || request > now
        || receipt > now
        || offset == 0
        || offset >= limit
        || !offset.is_multiple_of(PAGE)
    {
        return None;
    }
    let at = if pending {
        if request - receipt < WINDOW_MS {
            return None;
        }
        request
    } else {
        if receipt < request || receipt - request >= WINDOW_MS {
            return None;
        }
        receipt
    };
    Some((WINDOW_MS - (now - at)).max(0))
}

#[test]
fn wake_only_after_coherent_partial_pages() {
    let w = WINDOW_MS;
    let next = |now, ask, reply| wake_after_ms(now, ask, reply, 20, false, false);
    assert_eq!(next(12, 4, 10), Some(w - 2));
    assert_eq!(next(w + 10, 4, 10), Some(0));
    assert_eq!(next(i64::MAX, 0, 0), Some(0));
    assert_eq!(next(12, 11, 10), None);
    assert_eq!(next(12, 4, 13), None);
    assert_eq!(next(w, 0, w), None);
    let interrupted = |request| wake_after_ms(w + 20, request, 10, 20, true, true);
    assert_eq!(interrupted(w + 9), None);
    assert_eq!(interrupted(w + 10), Some(w - 10));
    assert_eq!(interrupted(w + 21), None);
    for offset in [0, 10, 4100, 8180, 8200, u16::MAX] {
        assert_eq!(wake_after_ms(10, 8, 9, offset, false, false), None);
    }
    assert_eq!(wake_after_ms(10, 8, 9, 8180, false, true), Some(w - 1));
}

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
    fn withdrawals_take_the_last_slot_in_either_order() {
        let rows = [Vacant, SameSource, Vacant, Vacant, IncomingPreferred];
        for (mask, expected) in [
            (0b10100, [Keep, Revise, Remember, Keep, Withdraw]),
            (0b10001, [Remember, Revise, Keep, Keep, Withdraw]),
            (0b11101, [Remember, Revise, Keep, Keep, Withdraw]),
        ] {
            let plan = plan_page(&rows, mask, 3, 1, 0).unwrap();
            assert_eq!(plan[..5], expected);
        }
        let reuse = plan_page(&rows, 0b11100, 1, 1, 0b01001).unwrap();
        assert_eq!(reuse[..5], [Propose, Revise, Remember, Remember, Withdraw]);
        let full = plan_page(&rows, 0b11100, 0, 0, 0b01001).unwrap();
        assert_eq!(full[..5], [Keep, Revise, Keep, Remember, Withdraw]);
    }

    #[test]
    fn page_does_not_spend_a_slot_on_a_blocked_row() {
        let rows = [Protected, Vacant, Vacant, SameSource, Vacant];
        let plan = plan_page(&rows, 1, 4, 2, 0).unwrap();
        assert_eq!(plan[..5], [Keep, Propose, Propose, Revise, Keep]);
        assert!(plan_page(&rows, 0, 4097, 0, 0).is_none());
        assert!(plan_page(&rows, 0, 0, 4097, 0).is_none());
        assert!(plan_page(&rows, 0, 0, 0, 32).is_none());
        assert!(plan_page(&rows, 32, 0, 0, 0).is_none());
        assert!(plan_page(&[Vacant; 21], 0, 0, 0, 0).is_none());
    }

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

/// Window support was introduced after request identifiers. Both grants
/// must survive the same authenticated profile update. Dropping the window
/// grant retires active requests even when their identifiers remain usable.
pub fn protocols_with_window(
    prior: u8,
    offered: u8,
    order: std::cmp::Ordering,
) -> Option<ProtocolUpdate> {
    const WINDOW: u8 = 8;
    if (prior | offered) & !(ALL_PROTOCOLS | WINDOW) != 0 {
        return None;
    }
    let mut update = protocols(prior & ALL_PROTOCOLS, offered & ALL_PROTOCOLS, order)?;
    let source = match order {
        std::cmp::Ordering::Less => prior,
        std::cmp::Ordering::Equal => prior & offered,
        std::cmp::Ordering::Greater => offered,
    };
    if update.accepted & TAGGED_HISTORY != 0 {
        update.accepted |= source & WINDOW;
    }
    update.retire_history |= prior & !update.accepted & WINDOW != 0;
    Some(update)
}

#[test]
fn windows_cannot_be_granted_or_restored_independently() {
    use std::cmp::Ordering::*;
    for a in 0..16 {
        for b in 0..16 {
            for order in [Less, Equal, Greater] {
                let active = protocols_with_window(a, b, order).unwrap();
                let legacy = protocols(a & 7, b & 7, order).unwrap();
                assert_eq!(active.accepted & 7, legacy.accepted);
                assert_eq!(active.retire_repair, legacy.retire_repair);
                assert!(active.accepted & 8 == 0 || active.accepted & 4 != 0);
                assert_eq!(active.retire_history, a & !active.accepted & 12 != 0);
            }
        }
    }
    assert_eq!(protocols_with_window(0, 8, Greater).unwrap().accepted, 0);
    assert_eq!(protocols_with_window(4, 12, Equal).unwrap().accepted, 4);
    assert_eq!(protocols_with_window(12, 4, Less).unwrap().accepted, 12);
    assert!(protocols_with_window(0, 16, Greater).is_none());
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

/// Issued lists stay immutable while their signatures are checked. The
/// contact may already have advanced by the time the check completes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RosterAction {
    Ignore,
    Update,
    RevokeOnly,
}

/// Classify before verification and again against the current contact.
/// A newer competing list may supersede membership, never a new signed
/// revocation. A statement admitted only for revocations stays restricted.
pub fn roster_action(
    current: u32,
    offered: u32,
    pinned: bool,
    new_revocation: bool,
    restricted: bool,
) -> Option<RosterAction> {
    const MAX: u32 = 1 << 30;
    if current > MAX || !(1..=MAX).contains(&offered) {
        return None;
    }
    let fresh = offered > current && (current == 0 || offered - current <= 16);
    Some(if fresh && !restricted {
        RosterAction::Update
    } else if pinned && new_revocation {
        RosterAction::RevokeOnly
    } else {
        RosterAction::Ignore
    })
}

#[cfg(test)]
mod roster_tests {
    use super::{RosterAction::*, roster_action as classify};

    #[test]
    fn concurrent_advance_preserves_only_unseen_revocations() {
        assert_eq!(classify(5, 6, true, true, false), Some(Update));
        for current in [6, 7, 1 << 30] {
            assert_eq!(classify(current, 6, true, true, false), Some(RevokeOnly));
            assert_eq!(classify(current, 6, true, false, false), Some(Ignore));
            assert_eq!(classify(current, 6, false, true, false), Some(Ignore));
        }
    }

    #[test]
    fn restricted_statements_cannot_gain_membership_authority() {
        assert_eq!(classify(0, 500, false, false, false), Some(Update));
        assert_eq!(classify(5, 21, true, false, false), Some(Update));
        assert_eq!(classify(5, 22, true, true, false), Some(RevokeOnly));
        assert_eq!(classify(6, 22, true, true, true), Some(RevokeOnly));
        assert_eq!(classify(6, 22, true, false, true), Some(Ignore));
        assert_eq!(classify(0, 0, true, true, false), None);
        assert_eq!(classify(0, u32::MAX, false, false, false), None);
        assert_eq!(classify(u32::MAX, 1, true, true, false), None);
    }
}

/// A pull and the response to a sibling's pull own independent reservations.
/// The caller matches the owner and opaque ticket in just that direction.
/// A response never advances the local pull. Only a committed accepted page
/// can do that, and provisional rows must not suppress a later full page.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Finish {
    Handoff,
    Page { end: bool, deferred: bool },
}

/// A digest-only reply cannot change the prior end-of-list bit. Full
/// pages are validated against their digest by the caller before commit.
pub fn receipt(
    offset: u16,
    count: u16,
    mutations: bool,
    stamped: bool,
    same: bool,
    end: bool,
    remembered_end: Option<bool>,
) -> bool {
    let limit = if mutations { CONTACTS * 2 } else { CONTACTS };
    if offset >= limit
        || !offset.is_multiple_of(PAGE)
        || count > PAGE.min(limit - offset)
        || (!end && offset + PAGE >= limit)
        || stamped != mutations
    {
        return false;
    }
    if same {
        stamped && count == 0 && remembered_end == Some(end)
    } else {
        remembered_end.is_none()
    }
}

#[test]
fn unchanged_pages_preserve_the_authenticated_boundary() {
    for end in [true, false] {
        let known = |count, prior| receipt(20, count, true, true, true, end, prior);
        assert!(known(0, Some(end)));
        assert!(!known(0, Some(!end)));
        assert!(!known(0, None));
        assert!(!known(1, Some(end)));
        assert!(!receipt(20, 0, false, false, true, end, Some(end)));
    }
    assert!(receipt(4080, 16, false, false, false, true, None));
    assert!(!receipt(4080, 17, false, false, false, true, None));
    assert!(receipt(8180, 12, true, true, false, true, None));
    assert!(!receipt(8180, 12, true, true, false, false, None));
    assert!(!receipt(8180, 13, true, true, false, true, None));
    assert!(!receipt(u16::MAX, 20, true, true, false, true, None));
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Progress {
    pub offset: u16,
    pub remember: bool,
}

pub fn finish(
    now: i64,
    debit: i64,
    received: Option<i64>,
    offset: u16,
    reserved: u16,
    mutations: bool,
    kind: Finish,
) -> Option<Progress> {
    if reserved != offset {
        return None;
    }
    let turn = match kind {
        Finish::Handoff => Turn::Retry,
        Finish::Page { .. } => Turn::Accept,
    };
    cursor(turn, now, Some(debit), received, offset, mutations)?;
    match kind {
        Finish::Handoff => Some(Progress {
            offset,
            remember: false,
        }),
        Finish::Page { end, deferred } => {
            let limit = if mutations { CONTACTS * 2 } else { CONTACTS };
            Some(Progress {
                offset: if end || offset + PAGE >= limit {
                    0
                } else {
                    offset + PAGE
                },
                remember: mutations && !deferred,
            })
        }
    }
}

#[cfg(test)]
mod finish_tests {
    use super::*;
    #[test]
    fn handoff_requires_an_unexpired_reservation_for_this_offset() {
        let run = |now, offset| finish(now, 10, None, 20, offset, true, Finish::Handoff);
        assert_eq!(run(9, 20), None);
        assert_eq!(run(10, 40), None);
        assert_eq!(
            run(10, 20),
            Some(Progress {
                offset: 20,
                remember: false
            })
        );
        assert_eq!(run(10 + WINDOW_MS, 20), None);
    }
    #[test]
    fn partial_pages_advance_without_suppressing_a_future_repair() {
        let run = |offset, mutations, end, deferred| {
            finish(
                10,
                10,
                None,
                offset,
                offset,
                mutations,
                Finish::Page { end, deferred },
            )
        };
        assert_eq!(
            run(20, true, false, true),
            Some(Progress {
                offset: 40,
                remember: false
            })
        );
        assert_eq!(
            run(20, true, true, false),
            Some(Progress {
                offset: 0,
                remember: true
            })
        );
        assert_eq!(
            run(4080, false, false, false),
            Some(Progress {
                offset: 0,
                remember: false
            })
        );
        assert_eq!(
            run(4080, true, false, false),
            Some(Progress {
                offset: 4100,
                remember: true
            })
        );
        assert_eq!(
            run(8180, true, false, false),
            Some(Progress {
                offset: 0,
                remember: true
            })
        );
        assert_eq!(
            finish(
                10,
                10,
                Some(9),
                0,
                0,
                false,
                Finish::Page {
                    end: true,
                    deferred: false
                }
            ),
            None
        );
    }
}

/// Pairing generation facts verified by the profile owner. No invitation
/// or remote clock can grant trust on its own.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PairingPhase {
    Waiting,
    Active,
    Closed,
}

#[derive(Clone, Copy, Debug)]
pub struct Pairing {
    pub phase: PairingPhase,
    pub removed: bool,
    pub blocked: bool,
    pub own: bool,
    pub pinned: bool,
    pub current: bool,
    pub retired_id: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ContactPlan {
    pub revive: bool,
    pub restart: bool,
    pub retry: bool,
    pub accept_traffic: bool,
    pub archive: bool,
}

impl Pairing {
    /// Force affects retry pacing alone. Simultaneous invitations can have
    /// distinct active request IDs. A retired ID cannot archive a re-pair.
    pub fn plan(self, since_attempt_us: i64, force: bool, after_revival: bool) -> ContactPlan {
        let open = !self.blocked && !self.removed;
        let waiting = open && self.phase == PairingPhase::Waiting;
        let closed = self.phase == PairingPhase::Closed;
        ContactPlan {
            revive: !self.own && !self.blocked && self.pinned && (self.removed || closed),
            restart: open && closed,
            retry: waiting && (force || since_attempt_us >= 30_000_000),
            accept_traffic: waiting && self.current && after_revival,
            archive: !self.own && !self.blocked && self.current && !self.retired_id,
        }
    }
}

/// Keep the local refusal after expiry. Only the retained address is pruned.
/// A direct message from a shared-group member may prompt a reminder. A
/// shared group's acknowledgements and session traffic never do.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Notice {
    Skip,
    Repeat,
    Prune,
}

pub fn notice(flags: u8, age_us: i64, since_reply_us: i64, window_us: i64) -> Option<Notice> {
    if flags >= 16 || window_us < 0 {
        return None;
    }
    let retained = flags & 1 != 0;
    let bound = flags & 2 != 0;
    let group = flags & 4 != 0;
    let shared_control = flags & 8 != 0;
    Some(if !retained {
        Notice::Skip
    } else if age_us > window_us {
        Notice::Prune
    } else if bound && !group && !shared_control && since_reply_us >= 600_000_000 {
        Notice::Repeat
    } else {
        Notice::Skip
    })
}

#[cfg(test)]
mod lifecycle_tests {
    use super::*;

    #[test]
    fn only_a_current_pairing_can_accept_traffic_or_archive_the_contact() {
        let waiting = Pairing {
            phase: PairingPhase::Waiting,
            removed: false,
            blocked: false,
            own: false,
            pinned: true,
            current: true,
            retired_id: false,
        };
        let late = waiting.plan(29_999_999, false, false);
        assert!(!late.retry && !late.accept_traffic);
        assert!(waiting.plan(30_000_000, false, true).retry);
        let old = Pairing {
            current: false,
            ..waiting
        }
        .plan(0, true, true);
        assert!(!old.accept_traffic && !old.archive);
        assert!(
            !Pairing {
                retired_id: true,
                ..waiting
            }
            .plan(0, true, true)
            .archive
        );
        let removed = Pairing {
            removed: true,
            ..waiting
        };
        let plan = removed.plan(0, true, true);
        assert!(plan.revive && !plan.restart && !plan.retry && !plan.accept_traffic);
        assert!(
            !Pairing {
                pinned: false,
                ..removed
            }
            .plan(0, true, true)
            .revive
        );
        assert!(
            !Pairing {
                blocked: true,
                ..removed
            }
            .plan(0, true, true)
            .revive
        );
        assert!(
            !Pairing {
                own: true,
                ..removed
            }
            .plan(0, true, true)
            .archive
        );
    }

    #[test]
    fn notice_expiry_and_group_traffic_are_independent() {
        assert_eq!(notice(3, 10, 600_000_000, 10), Some(Notice::Repeat));
        assert_eq!(notice(3, 10, 599_999_999, 10), Some(Notice::Skip));
        assert_eq!(notice(7, 10, i64::MAX, 10), Some(Notice::Skip));
        assert_eq!(notice(11, 10, i64::MAX, 10), Some(Notice::Skip));
        assert_eq!(notice(1, 11, 0, 10), Some(Notice::Prune));
        assert_eq!(notice(0, 11, 0, 10), Some(Notice::Skip));
        assert_eq!(notice(16, 11, 0, 10), None);
    }
}

/// Local direct invitation decisions. A signed group profile is not a
/// pairing approval. A name match with different keys remains quarantined,
/// even if this user accepts the remote pairing request.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Invitation {
    Stale,
    SelfInvite,
    Duplicate,
    OutsideGroup,
    Reconnect,
    Crossed,
    Queue,
    QueueForReview,
    Accept,
    AcceptForReview,
    Decline,
    Cancel,
    Ignore,
}

pub fn invitation(origin: u8, bits: u16) -> Option<Invitation> {
    use Invitation::*;
    if origin > 4 || bits > 1023 {
        return None;
    }
    let current = bits & 1 != 0;
    let own = bits & 2 != 0;
    let known = bits & 4 != 0;
    let pinned = bits & 8 != 0;
    let reconnect = bits & 16 != 0;
    let waiting = bits & 32 != 0;
    let blocked = bits & 64 != 0;
    let predecessor = bits & 128 != 0;
    let member = bits & 256 != 0;
    let requested = bits & 512 != 0;
    Some(match origin {
        _ if !current => Stale,
        4 if known && waiting && !own => Cancel,
        4 => Ignore,
        3 if requested && !own => Decline,
        3 => Ignore,
        1 if !requested => Stale,
        2 if !member || own => OutsideGroup,
        _ if own => SelfInvite,
        1 if known && pinned && waiting && !blocked && !reconnect => Crossed,
        0 | 1 if known && pinned && reconnect && !blocked => Reconnect,
        _ if known => Duplicate,
        1 if predecessor => AcceptForReview,
        1 => Accept,
        _ if predecessor => QueueForReview,
        _ => Queue,
    })
}

#[test]
fn invitations_do_not_confer_approval_through_a_group_or_name_match() {
    use Invitation::*;
    assert_eq!(invitation(0, 1), Some(Queue));
    assert_eq!(invitation(0, 3), Some(SelfInvite));
    assert_eq!(invitation(2, 1), Some(OutsideGroup));
    assert_eq!(invitation(2, 257), Some(Queue));
    assert_eq!(invitation(2, 385), Some(QueueForReview));
    assert_eq!(invitation(1, 513), Some(Accept));
    assert_eq!(invitation(1, 641), Some(AcceptForReview));
    assert_eq!(invitation(1, 557), Some(Crossed));
    assert_eq!(invitation(1, 549), Some(Duplicate));
    assert_eq!(invitation(1, 621), Some(Duplicate));
    assert_eq!(invitation(1, 541), Some(Reconnect));
    assert_eq!(invitation(3, 513), Some(Decline));
    assert_eq!(invitation(4, 37), Some(Cancel));
    assert_eq!(invitation(4, 5), Some(Ignore));
    for origin in 0..=4 {
        assert_eq!(invitation(origin, 1022), Some(Stale));
    }
    assert_eq!(invitation(5, 1), None);
    assert_eq!(invitation(0, 1024), None);
}

/// Opening a v1 invitation is distinct from an authenticated profile.
/// An explicit response belongs to its request. Ordinary authenticated
/// traffic may still prove acceptance when simultaneous requests cross.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Exchange {
    Ignore,
    Request,
    Answer,
    Profile,
    Implied,
    Accepted,
    Declined,
}

pub fn exchange(response: u8, bits: u16) -> Option<Exchange> {
    use Exchange::*;
    if bits > 2047 || response > 2 {
        return None;
    }
    let current = bits & 1 != 0;
    let encrypted = bits & 2 != 0;
    let known = bits & 4 != 0;
    let pinned = bits & 8 != 0;
    let blocked = bits & 16 != 0;
    let waiting = bits & 32 != 0;
    let closed = bits & 64 != 0;
    let matched = bits & 128 != 0;
    let retired = bits & 256 != 0;
    let after_revival = bits & 512 != 0;
    let replaced = bits & 1024 != 0;
    Some(
        if !current || blocked || retired || replaced || known && !pinned {
            Ignore
        } else if !encrypted {
            if response != 0 {
                Ignore
            } else if !known || closed {
                Request
            } else {
                Answer
            }
        } else if !known || response != 0 && !matched {
            Ignore
        } else if closed || !waiting || !after_revival {
            Profile
        } else {
            match response {
                1 => Accepted,
                2 => Declined,
                _ => Implied,
            }
        },
    )
}

/// A decline must be encrypted but does not authorize disclosing the
/// sender's account device list, addresses or private capabilities.
pub fn exchange_fields(response: u8, known: bool, own: bool) -> Option<u8> {
    if response > 2 || !known && response != 0 {
        return None;
    }
    let private = known && response != 2;
    let bare = response == 0;
    let capabilities = private || (!own && bare);
    Some(u8::from(private) | (u8::from(bare) << 1) | (u8::from(capabilities) << 2))
}

/// Compact pending requests in arrival order. Only another row from
/// the same device may reuse an unexpired request id. The oldest request
/// is displaced only when the live inbox is already full.
pub fn pending_requests(count: u8, facts: u64) -> Option<u32> {
    if count > 20 || facts >> (3 * count) != 0 {
        return None;
    }
    let mut keep = 0u32;
    for i in 0..count {
        let row = (facts >> (3 * i)) & 7;
        if row & 1 != 0 || row & 2 != 0 {
            continue;
        }
        if row & 4 != 0 {
            return None;
        }
        keep |= 1 << i;
    }
    if keep.count_ones() == 20 {
        keep &= keep - 1;
    }
    Some(keep)
}

#[test]
fn explicit_responses_cannot_retire_a_new_request_or_share_private_profiles() {
    use Exchange::*;
    let live = 1 | 2 | 4 | 8 | 32 | 128 | 512;
    assert_eq!(exchange(1, live), Some(Accepted));
    assert_eq!(exchange(2, live), Some(Declined));
    assert_eq!(exchange(1, live ^ 128), Some(Ignore));
    assert_eq!(exchange(2, live ^ 128), Some(Ignore));
    assert_eq!(exchange(0, live ^ 128), Some(Implied));
    assert_eq!(exchange(0, live ^ 2), Some(Answer));
    assert_eq!(exchange(0, 1), Some(Request));
    assert_eq!(exchange(0, 1 | 4 | 8 | 64), Some(Request));
    assert_eq!(exchange(1, live | 256), Some(Ignore));
    assert_eq!(exchange(1, live | 64), Some(Profile));
    assert_eq!(exchange_fields(2, true, false), Some(0));
    assert_eq!(exchange_fields(1, true, false), Some(5));
    assert_eq!(exchange_fields(0, false, true), Some(2));
    assert_eq!(exchange_fields(0, true, true), Some(7));
    assert_eq!(exchange_fields(1, false, true), None);
    assert_eq!(pending_requests(20, 0), Some(0x000f_fffe));
    assert_eq!(pending_requests(3, 1 | (6 << 3)), Some(4));
    assert_eq!(pending_requests(1, 4), None);
    assert_eq!(pending_requests(21, 0), None);
}

/// A route update may refresh an authenticated profile without proving a
/// round trip. A cable reply is stronger, requiring the original live probe
/// and explicit confirmation of the probed address before learning ports.
pub fn route_update(flags: u16) -> Option<u8> {
    if flags > 2047 {
        return None;
    }
    let current = flags & 1 != 0;
    let request = flags & 2 != 0;
    let tagged = flags & 4 != 0;
    let pending = flags & 8 != 0;
    let matched = flags & 16 != 0;
    let cable = flags & 32 != 0;
    let awaiting = flags & 64 != 0;
    let proved = flags & 128 != 0;
    let live = flags & 256 != 0;
    let heartbeat = flags & 512 != 0;
    let cable_pending = flags & 1024 != 0;
    let echo = tagged && !request;
    let correlated = echo && pending && matched;
    if !current
        || echo && pending && !matched
        || !request
            && (cable || cable_pending)
            && !(cable && cable_pending && correlated && awaiting)
    {
        return Some(0);
    }
    let proof = correlated && cable && proved;
    Some(
        1 | (u8::from(request) << 1)
            | (u8::from(live && !echo) << 2)
            | (u8::from(correlated) << 3)
            | (u8::from(proof) << 4)
            | (u8::from(correlated && heartbeat) << 5)
            | (u8::from(!cable || request || proof) << 6),
    )
}

/// Resolve a verified invite against pinned keys and the highest accepted
/// feature version. A compatible copy cannot withdraw newer capabilities.
pub fn profile_update(flags: u16, current: i64, incoming: i64) -> Option<u8> {
    if flags > 511 {
        return None;
    }
    let allowed = flags & 1 != 0;
    let identity = flags & 2 != 0;
    let pinned = flags & 4 != 0;
    let signed = flags & 8 != 0;
    let verified = flags & 16 != 0;
    let advertised = flags & 32 != 0;
    let changed = flags & 64 != 0;
    let features_changed = flags & 128 != 0;
    let bio = flags & 256 != 0;
    if !allowed || !identity {
        return Some(0);
    }
    if !pinned {
        return Some(1);
    }
    let verify = signed && !verified;
    let take = advertised && incoming >= current;
    if !(changed || verify || take && (features_changed || current != incoming)) {
        return Some(2);
    }
    Some(3 | (u8::from(take) << 2) | (u8::from(verify) << 3) | (u8::from(bio) << 4))
}

#[test]
fn route_acknowledgement_and_profile_refresh_have_independent_authority() {
    // An unsolicited echo carries no clock sample or route confirmation.
    assert_eq!(route_update(1 | 4 | 256), Some(65));
    assert_eq!(route_update(1 | 2 | 4 | 256), Some(71));
    let echo = 1 | 4 | 8 | 16;
    assert_eq!(route_update(echo | 512), Some(105));
    let cable = echo | 32 | 64 | 128 | 1024;
    assert_eq!(route_update(cable), Some(89));
    assert_eq!(route_update(cable ^ 128), Some(9));
    for bit in [1, 4, 8, 16, 32, 64, 1024] {
        assert_eq!(route_update(cable ^ bit), Some(0));
    }
    assert_eq!(profile_update(3, 0, 0), Some(1));
    assert_eq!(profile_update(7 | 8, 0, 0), Some(11));
    assert_eq!(profile_update(7 | 32 | 128, 2, 1), Some(2));
    assert_eq!(profile_update(7 | 32 | 128 | 256, 2, 2), Some(23));
    assert_eq!(profile_update(7 | 32, 1, 2), Some(7));
}

/// Automatic polls, explicit diagnostics and a resumed chat have distinct
/// boundaries. A forced diagnostic still cannot send to a retired peer or
/// start a second probe while a send is waiting for its route.
pub fn heartbeat(flags: u16, interval: i64, success: i64, attempt: i64) -> Option<u8> {
    if flags > 2047 || interval < 0 {
        return None;
    }
    let cold = flags & 1 != 0;
    let android = flags & 2 != 0;
    let foreground = flags & 4 != 0;
    let runtime = flags & 8 != 0;
    let calls = flags & 16 != 0;
    let sendable = flags & 32 != 0;
    let busy = flags & 64 != 0;
    let force = flags & 128 != 0;
    let resume = flags & 256 != 0;
    let automatic = !cold && (!android || foreground || runtime || calls);
    let recent = flags & 512 != 0 && (success < interval || (resume && success == interval))
        || flags & 1024 != 0 && attempt < interval;
    let due = sendable && !busy && (force || (automatic && !recent));
    Some(u8::from(automatic) | (u8::from(due) << 1))
}

/// A path by itself is not a two-way conversation. The caller reports
/// only authenticated contact traffic and round trips, in microseconds.
pub fn presence(flags: u8, success: i64, signal: i64) -> Option<u8> {
    if flags > 3 {
        return None;
    }
    const MINUTE: i64 = 60_000_000;
    Some(if flags & 1 != 0 && success <= 2 * MINUTE {
        0
    } else if flags & 2 != 0 && signal <= 10 * MINUTE {
        1
    } else if flags & 1 != 0 && success <= 1440 * MINUTE {
        2
    } else {
        3
    })
}

/// A recently superseded carrier digest cannot suppress a capabilities
/// refresh. The same unknown digest gets a longer cooldown.
pub fn refresh(flags: u8, age: i64) -> Option<u8> {
    if flags > 63 {
        return None;
    }
    let sendable = flags & 1 != 0;
    let carrier = flags & 2 != 0;
    let superseded = flags & 4 != 0;
    let capabilities = flags & 8 != 0;
    let asked = flags & 16 != 0;
    let repeated = flags & 32 != 0;
    let minutes = if repeated { 360 } else { 10 };
    Some(if !sendable || (asked && age < minutes * 60_000_000) {
        0
    } else if capabilities {
        2
    } else {
        u8::from(carrier && !superseded)
    })
}

#[test]
fn periodic_heartbeat_and_resume_have_distinct_traffic_boundaries() {
    let ready = 32 | 512 | 1024;
    assert_eq!(heartbeat(ready, 90, 90, 90), Some(3));
    assert_eq!(heartbeat(ready | 256, 90, 90, 90), Some(1));
    assert_eq!(heartbeat(ready | 256, 90, 91, 90), Some(3));
    assert_eq!(heartbeat(ready | 2, 90, 91, 90), Some(0));
    for allowed in [4, 8, 16] {
        assert_eq!(heartbeat(ready | 2 | allowed, 90, 91, 90), Some(3));
        assert_eq!(heartbeat(ready | 3 | allowed, 90, 91, 90), Some(0));
    }
    assert_eq!(heartbeat(ready | 1 | 128, 90, 0, 0), Some(2));
    assert_eq!(heartbeat(ready | 1 | 128 | 64, 90, 0, 0), Some(0));
    assert_eq!(heartbeat(128, 0, 0, 0), Some(1));
    assert_eq!(heartbeat(2048, 0, 0, 0), None);
    assert_eq!(heartbeat(0, -1, 0, 0), None);
}

#[test]
fn recent_traffic_and_profile_refresh_boundaries() {
    const MINUTE: i64 = 60_000_000;
    assert_eq!(presence(0, 0, 0), Some(3));
    assert_eq!(presence(3, 2 * MINUTE, 0), Some(0));
    assert_eq!(presence(3, 2 * MINUTE + 1, 10 * MINUTE), Some(1));
    assert_eq!(presence(3, 1440 * MINUTE, 10 * MINUTE + 1), Some(2));
    assert_eq!(presence(3, 1440 * MINUTE + 1, 10 * MINUTE + 1), Some(3));
    assert_eq!(presence(4, 0, 0), None);
    assert_eq!(refresh(3, 0), Some(1));
    assert_eq!(refresh(7, 0), Some(0));
    assert_eq!(refresh(15, 0), Some(2));
    assert_eq!(refresh(19, 10 * MINUTE - 1), Some(0));
    assert_eq!(refresh(19, 10 * MINUTE), Some(1));
    assert_eq!(refresh(51, 360 * MINUTE - 1), Some(0));
    assert_eq!(refresh(51, 360 * MINUTE), Some(1));
    assert_eq!(refresh(64, 0), None);
}

/// Three independent live samples must agree. Echoes of our own clock
/// are screened at route admission. Zero means no correction.
pub fn clock_offset(ages: [i64; 3], gaps: [i64; 3]) -> i64 {
    if ages
        .into_iter()
        .any(|age| !(0..=86_400_000_000).contains(&age))
    {
        return 0;
    }
    let [a, b, c] = gaps;
    let low = a.min(b).min(c);
    let high = a.max(b).max(c);
    if high.abs_diff(low) > 30_000_000 || low.unsigned_abs() < 60_000_000 {
        0
    } else {
        low
    }
}

/// A cold-mode announcement carries the sending time of that decision.
/// Both assertions and withdrawals participate in ordering.
pub fn cold_update(has_previous: bool, delta: i64, minutes: i64) -> u8 {
    if has_previous && delta < 0 {
        0
    } else if (0..=1440).contains(&minutes) {
        1
    } else {
        2
    }
}

/// Negative removes an expired answer, zero retains a running pause,
/// positive is the next possible pause (minutes) after a store fallback.
pub fn cold_route(age: i64, remaining: i64, minutes: i64) -> i32 {
    if !(0..=172_800_000_000).contains(&age) || !(0..=1440).contains(&minutes) {
        -1
    } else if remaining > 0 {
        0
    } else if minutes == 0 {
        60
    } else {
        minutes.min(60) as i32
    }
}

pub fn link_status(flags: u8, success: i64, signal: i64, failure: i64) -> Option<u8> {
    if flags > 7 {
        return None;
    }
    const WINDOW: i64 = 1_800_000_000;
    let incoming = flags & 2 != 0 && signal < WINDOW;
    let failed = flags & 4 != 0 && failure < WINDOW && (flags & 1 == 0 || failure < success);
    Some(if failed {
        if incoming { 1 } else { 2 }
    } else if flags & 1 != 0 && success < WINDOW {
        0
    } else if incoming {
        1
    } else {
        3
    })
}

/// The same seven-day limit applies on restore, display and update.
/// A tied revision with a different status is a legitimate change.
pub fn link_report(flags: u8, age: i64, prior: i64) -> Option<u8> {
    if flags > 7 {
        return None;
    }
    let known = flags & 1 != 0;
    let previous = flags & 2 != 0;
    let same = flags & 4 != 0;
    let fresh = (0..604_800_000_000).contains(&age);
    let take = fresh && known && (!previous || age < prior || (age == prior && !same));
    Some(u8::from(fresh) | (u8::from(take) << 1))
}

#[test]
fn live_samples_expire_even_without_new_traffic() {
    let hour = 3_600_000_000;
    assert_eq!(
        clock_offset([24 * hour, 1, 0], [hour, hour + 25_000_000, hour]),
        hour
    );
    assert_eq!(clock_offset([24 * hour + 1, 1, 0], [hour; 3]), 0);
    assert_eq!(clock_offset([-1, 1, 0], [hour; 3]), 0);
    assert_eq!(clock_offset([0; 3], [i64::MIN, 0, i64::MAX]), 0);
    assert_eq!(cold_update(true, -1, 5), 0);
    assert_eq!(cold_update(true, 0, 1440), 1);
    assert_eq!(cold_update(true, 1, -1), 2);
    assert_eq!(cold_route(48 * hour, 0, 0), 60);
    assert_eq!(cold_route(48 * hour + 1, 0, 0), -1);
    assert_eq!(cold_route(0, 1, 42), 0);
    assert_eq!(cold_route(0, 0, 42), 42);
}

#[test]
fn link_reports_require_visibility_and_preserve_newer_rows() {
    let expiry = 604_800_000_000;
    assert_eq!(link_report(1, expiry, 0), Some(0));
    assert_eq!(link_report(1, -1, 0), Some(0));
    assert_eq!(link_report(1, expiry - 1, 0), Some(3));
    assert_eq!(link_report(0, 1, 0), Some(1));
    assert_eq!(link_report(3, 10, 9), Some(1));
    assert_eq!(link_report(3, 10, 10), Some(3));
    assert_eq!(link_report(7, 10, 10), Some(1));
    assert_eq!(link_report(8, 0, 0), None);
    assert_eq!(link_status(7, 100, 100, 99), Some(1));
    assert_eq!(link_status(7, 100, 100, 100), Some(0));
    assert_eq!(link_status(5, 100, 0, 99), Some(2));
    assert_eq!(link_status(0, 0, 0, 0), Some(3));
}

/// Only a live peer receives policy updates. Clearing a carry grant
/// also retires reservations even when the peer is currently offline.
pub fn route_edit(flags: u8, from: u64, to: u64) -> Option<u8> {
    if flags > 63 {
        return None;
    }
    if flags & 1 == 0 {
        return Some(0);
    }
    let sendable = flags & 2 != 0;
    let global = flags & 4 != 0;
    let carried = flags & 8 != 0;
    let carry = flags & 16 != 0;
    let refusals = flags & 32 != 0;
    let advertise = sendable && global && (from != to || carried != carry);
    Some(
        1 | (u8::from(!carry) << 1)
            | (u8::from(advertise) << 2)
            | (u8::from(sendable && refusals) << 3),
    )
}

/// The last authenticated observation counts even when the refused
/// classes were unchanged. A future clock can hold a change for at most
/// five minutes past local receipt. Never roll a bound marker backwards.
pub fn refusal_time(flags: u8, sent: i64, prior: i64, now: i64) -> Option<i64> {
    if flags > 3 || flags & 1 == 0 {
        return None;
    }
    let revision = sent.min(now.saturating_add(300_000_000));
    (flags & 2 == 0 || revision > prior).then_some(revision)
}

#[test]
fn carrier_changes_and_repeated_refusals_are_bound_to_live_contacts() {
    assert_eq!(route_edit(0, 0, 1), Some(0));
    assert_eq!(route_edit(7, 0, 1), Some(7));
    assert_eq!(route_edit(7, 1, 1), Some(3));
    assert_eq!(route_edit(15, 1, 1), Some(7));
    assert_eq!(route_edit(63, 1, 1), Some(9));
    assert_eq!(route_edit(61, 1, 2), Some(1));
    assert_eq!(route_edit(64, 0, 0), None);
    assert_eq!(refusal_time(1, i64::MAX, 0, 5), Some(300_000_005));
    assert_eq!(refusal_time(3, 10, 10, 0), None);
    assert_eq!(refusal_time(3, 9, 10, 0), None);
    assert_eq!(refusal_time(3, 11, 10, 0), Some(11));
    assert_eq!(refusal_time(3, i64::MAX, 300_000_005, 0), None);
    assert_eq!(refusal_time(2, 11, 10, 0), None);
    assert_eq!(refusal_time(4, 11, 10, 0), None);
}
