//! Contact decisions use fixed-width inputs. Page admission takes up to
//! 20 classifications, three bits per row, low-order row first.
use conest_core::contacts::{Action, Local, plan_page};

/// Five live-count bits, thirteen withdrawal-offset bits, five withdrawal
/// count bits, and a boundary (more, terminal, look ahead one).
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_projection_v1(offset: i64, contacts: i64, mutations: i64) -> i64 {
    let (Ok(offset), Ok(contacts), 0..=1) = (offset.try_into(), contacts.try_into(), mutations)
    else {
        return -1;
    };
    let Some(page) = conest_core::contacts::project(offset, contacts, mutations == 1) else {
        return -1;
    };
    pack_projection(page)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_withdrawals_v1(offset: i64, contacts: i64, eligible: i64) -> i64 {
    let (Ok(offset), Ok(contacts), Ok(eligible)) =
        (offset.try_into(), contacts.try_into(), eligible.try_into())
    else {
        return -1;
    };
    conest_core::contacts::project_withdrawals(offset, contacts, eligible)
        .map_or(-1, pack_projection)
}

fn pack_projection(page: conest_core::contacts::Projection) -> i64 {
    let boundary = page.terminal.map_or(2, i64::from);
    i64::from(page.live)
        | (i64::from(page.skip) << 5)
        | (i64::from(page.take) << 18)
        | (boundary << 23)
}

#[test]
fn visible_withdrawal_counts_include_the_first_record_after_4096() {
    let plan = conest_contact_withdrawals_v1;
    assert_eq!(plan(0, 19, 2), 19 | (1 << 18));
    assert_eq!(plan(0, 19, 1), 19 | (1 << 18) | (1 << 23));
    assert_eq!(plan(4100, 4, 4097), (4096 << 5) | (1 << 18) | (1 << 23));
    assert_eq!(
        plan(8180, 0, i64::MAX),
        (8180 << 5) | (12 << 18) | (1 << 23)
    );
    for args in [(0, 1, -1), (-1, 1, 0), (0, -1, 0), (19, 1, 1), (8200, 0, 1)] {
        assert_eq!(plan(args.0, args.1, args.2), -1);
    }
}

#[test]
fn projected_withdrawals_never_extend_the_wire_limit() {
    let plan = conest_contact_projection_v1;
    assert_eq!(plan(0, 21, 1), 20);
    assert_eq!(plan(0, 20, 1), 20 | (2 << 23));
    assert_eq!(plan(0, 20, 0), 20 | (1 << 23));
    assert_eq!(plan(20, 25, 1), 5 | (15 << 18) | (2 << 23));
    assert_eq!(
        plan(8180, i64::MAX, 1),
        (4084 << 5) | (12 << 18) | (1 << 23)
    );
    for args in [
        (1, 1, 1),
        (4100, 1, 0),
        (0, -1, 1),
        (0, 1, 2),
        (65536, 1, 0),
    ] {
        assert_eq!(plan(args.0, args.1, args.2), -1);
    }
}

/// Flags describe the local record and the authority behind the row.
/// Only the relative order of authenticated source IDs crosses the ABI.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_source_v1(local: i64, evidence: i64, order: i64) -> i64 {
    use conest_core::contacts::Draft;
    if !(0..=255).contains(&local) || !(0..=127).contains(&evidence) || !(-1..=1).contains(&order) {
        return -1;
    }
    let draft = Draft {
        present: local & 1 != 0,
        pending: local & 2 != 0,
        archived: local & 4 != 0,
        conflicting_keys: local & 8 != 0,
        hidden: local & 16 != 0,
        trusted_key: local & 32 != 0,
        replacement: local & 64 != 0,
        verified: local & 128 != 0,
        account_device: evidence & 1 != 0,
        removed: evidence & 2 != 0,
        withdrawn: evidence & 4 != 0,
        invited: evidence & 8 != 0,
        same_identity: evidence & 16 != 0,
        unedited: evidence & 32 != 0,
        authorized: evidence & 64 != 0,
    };
    match draft.classify(order.cmp(&0)) {
        Local::Protected => 0,
        Local::Vacant => 1,
        Local::SameSource => 2,
        Local::IncomingPreferred => 3,
        Local::CurrentPreferred => 4,
    }
}

#[test]
fn source_requires_a_current_author() {
    let source = conest_contact_source_v1;
    assert_eq!(source(0, 0, 0), 1);
    for order in -1..=1 {
        assert_eq!(
            source(3, 112, order),
            if order == 0 {
                2
            } else if order < 0 {
                3
            } else {
                4
            }
        );
        for changed in [1, 7, 11, 19, 35, 67, 131] {
            assert_eq!(source(changed, 112, order), 0);
        }
        for stale in [48, 80, 96, 113, 114, 116, 120] {
            assert_eq!(source(3, stale, order), 0);
        }
    }
    for bad in [-2, 256, i64::MAX] {
        assert_eq!(source(bad, 112, 0), -1);
        assert_eq!(source(3, bad, 0), -1);
        assert_eq!(source(3, 112, bad), -1);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_page_v1(count: i64, states: i64, removed: i64, room: i64) -> i64 {
    conest_contact_page_v2(count, states, removed, room, 4096, 0)
}

/// Additional capacity for proposal evidence and a mask of rows whose
/// evidence slots are already occupied by the same device IDs.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_page_v2(
    count: i64,
    states: i64,
    removed: i64,
    room: i64,
    evidence: i64,
    recorded: i64,
) -> i64 {
    if !(0..=20).contains(&count) || states >> (count * 3) != 0 {
        return -1;
    }
    let (Ok(removed), Ok(room), Ok(evidence), Ok(recorded)) = (
        u32::try_from(removed),
        u16::try_from(room),
        u16::try_from(evidence),
        u32::try_from(recorded),
    ) else {
        return -1;
    };
    let mut rows = [Local::Protected; 20];
    let input = &mut rows[..count as usize];
    for (i, row) in input.iter_mut().enumerate() {
        *row = match (states >> (i * 3)) & 7 {
            0 => Local::Protected,
            1 => Local::Vacant,
            2 => Local::SameSource,
            3 => Local::IncomingPreferred,
            4 => Local::CurrentPreferred,
            _ => return -1,
        };
    }
    let Some(actions) = plan_page(input, removed, room, evidence, recorded) else {
        return -1;
    };
    let mut result = 0;
    for (i, action) in actions[..input.len()].iter().enumerate() {
        let code = match action {
            Action::Keep => 0,
            Action::Propose => 1,
            Action::Revise => 2,
            Action::Withdraw => 3,
            Action::Remember => 4,
        };
        result |= code << (i * 3);
    }
    result
}

/// Only for an outstanding offset-zero ticket. -1 denotes no prior page.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_first_wake_v1(now: i64, request: i64, receipt: i64) -> i64 {
    conest_core::contacts::first_wake_after_ms(now, request, (receipt != -1).then_some(receipt))
        .unwrap_or(-1)
}

#[test]
fn first_ticket_does_not_change_the_partial_page_contract() {
    let wake = conest_contact_first_wake_v1;
    assert_eq!(wake(100, 10, -1), 17_999_910);
    assert_eq!(wake(100, 10, -2), -1);
    assert_eq!(wake(100, 10, 0), -1);
    assert_eq!(wake(36_000_000, 18_000_000, 0), 0);
    assert_eq!(conest_contact_wake_v1(100, 10, -1, 0, 1, 1), -1);
}

/// A nonnegative delay grants one eligibility check, never a handoff.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_wake_v1(
    now: i64,
    request: i64,
    receipt: i64,
    offset: i64,
    pending: i64,
    mutations: i64,
) -> i64 {
    let Ok(offset) = u16::try_from(offset) else {
        return -1;
    };
    if !matches!(pending, 0 | 1) || !matches!(mutations, 0 | 1) {
        return -1;
    }
    conest_core::contacts::wake_after_ms(
        now,
        request,
        receipt,
        offset,
        pending == 1,
        mutations == 1,
    )
    .unwrap_or(-1)
}

#[test]
fn wake_rejects_malformed_or_completed_ranges() {
    let wake = conest_contact_wake_v1;
    assert_eq!(wake(100, 8, 10, 20, 0, 0), 17_999_910);
    assert_eq!(wake(100, 8, 10, 20, 1, 0), -1);
    assert_eq!(wake(100, 8, 10, 0, 0, 0), -1);
    assert_eq!(wake(100, 8, 10, 65556, 0, 0), -1);
    assert_eq!(wake(100, 8, 10, 20, 2, 0), -1);
    assert_eq!(wake(100, 8, 10, 20, 0, -1), -1);
    assert_eq!(wake(36_000_000, 18_000_000, 0, 4100, 1, 1), 0);
}

/// The sole missing timestamp sentinel is -1. Negative return values
/// have no usable cursor. All six arguments fit in registers on 64-bit.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_cursor_v1(
    turn: i64,
    now: i64,
    debit: i64,
    received: i64,
    offset: i64,
    mutations: i64,
) -> i64 {
    use conest_core::contacts::{Turn, cursor};
    let turn = match turn {
        0 => Turn::Pull,
        1 => Turn::Serve,
        2 => Turn::Accept,
        3 => Turn::Retry,
        _ => return -1,
    };
    let Ok(offset) = u16::try_from(offset) else {
        return -1;
    };
    if !matches!(mutations, 0 | 1) {
        return -1;
    }
    cursor(
        turn,
        now,
        (debit != -1).then_some(debit),
        (received != -1).then_some(received),
        offset,
        mutations == 1,
    )
    .map_or(-1, i64::from)
}

#[cfg(test)]
mod tests {
    use super::conest_contact_page_v1 as page;
    #[test]
    fn rejects_invalid_and_caps_admission() {
        assert_eq!(page(21, 0, 0, 0), -1);
        assert_eq!(page(1, 5, 0, 1), -1);
        assert_eq!(page(1, 1, 2, 1), -1);
        assert_eq!(page(20, -1, 0, 1), -1);
        assert_eq!(page(2, 9, 0, 1), 1);
        assert_eq!(
            page(3, 1 | (2 << 3) | (4 << 6), 7, 0),
            4 | (3 << 3) | (3 << 6)
        );
    }

    #[test]
    fn evidence_slots_are_checked_before_narrowing() {
        use super::conest_contact_page_v2 as admit;
        assert_eq!(admit(2, 9, 2, 2, 1, 0), 4 << 3);
        assert_eq!(admit(2, 9, 2, 2, 1, 2), 1 | (4 << 3));
        assert_eq!(admit(2, 9, 2, 2, 0, 1), 1);
        assert_eq!(admit(2, 9, 2, 2, 0, 4), -1);
        for invalid in [-1, 4097, 65536, 1 << 32, i64::MAX] {
            assert_eq!(admit(2, 9, 2, 2, invalid, 0), -1);
            assert_eq!(admit(2, 9, 2, 2, 1, invalid), -1);
            assert_eq!(admit(2, 9, invalid, 2, 1, 0), -1);
        }
        let states = ((1_i64 << 60) - 1) / 7;
        assert_eq!(admit(20, states, 1 << 19, 20, 1, 0), 4 << 57);
        assert_eq!(admit(20, states, 0, 20, 20, 0), page(20, states, 0, 20));
    }

    #[test]
    fn cursor_boundary_refuses_invalid_or_stale_values() {
        use super::conest_contact_cursor_v1 as select;
        assert_eq!(select(0, 100, -1, -1, 20, 1), 20);
        assert_eq!(select(2, 100, 90, -1, 20, 0), 20);
        assert_eq!(select(2, 100, -1, -1, 20, 1), -1);
        assert_eq!(select(4, 100, -1, -1, 20, 1), -1);
        assert_eq!(select(0, 100, -2, -1, 20, 1), -1);
        assert_eq!(select(0, 100, -1, -1, 20, 2), -1);
        assert_eq!(select(0, 100, -1, -1, 65536, 0), -1);
        assert_eq!(select(0, 100, -1, -1, -1, 0), -1);
    }
}

/// Bits 0..2 carry the accepted sibling capabilities. Bits 3 and 4
/// retire contact and history operations respectively. No pointers.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sibling_protocols_v1(prior: i64, offered: i64, order: i64) -> i64 {
    let (Ok(prior), Ok(offered), -1..=1) = (u8::try_from(prior), u8::try_from(offered), order)
    else {
        return -1;
    };
    let Some(update) = conest_core::contacts::protocols(prior, offered, order.cmp(&0)) else {
        return -1;
    };
    i64::from(update.accepted)
        | (i64::from(update.retire_repair) << 3)
        | (i64::from(update.retire_history) << 4)
}

/// The fourth accepted bit permits a bounded window on tagged requests.
/// Repair and history cancellation flags move to bits 4 and 5 in v2.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sibling_protocols_v2(prior: i64, offered: i64, order: i64) -> i64 {
    let (Ok(prior), Ok(offered), -1..=1) = (u8::try_from(prior), u8::try_from(offered), order)
    else {
        return -1;
    };
    let Some(update) = conest_core::contacts::protocols_with_window(prior, offered, order.cmp(&0))
    else {
        return -1;
    };
    i64::from(update.accepted)
        | (i64::from(update.retire_repair) << 4)
        | (i64::from(update.retire_history) << 5)
}

#[test]
fn windows_require_the_extended_profile_abi() {
    let decide = conest_sibling_protocols_v2;
    assert_eq!(conest_sibling_protocols_v1(0, 12, 1), -1);
    assert_eq!(decide(0, 12, 1), 12);
    assert_eq!(decide(0, 8, 1), 0);
    assert_eq!(decide(12, 4, 0), 36);
    assert_eq!(decide(15, 0, 1), 48);
    assert_eq!(decide(0, 16, 1), -1);
    assert_eq!(decide(256, 0, 1), -1);
    assert_eq!(decide(0, 0, 2), -1);
}

#[cfg(test)]
mod protocol_tests {
    use super::conest_sibling_protocols_v1 as select;

    #[test]
    fn protocol_abi_checks_every_argument() {
        for bad in [-1, 8, 256, i64::MAX] {
            assert_eq!(select(bad, 0, 1), -1);
            assert_eq!(select(0, bad, -1), -1);
        }
        for bad in [i64::MIN, -2, 2, i64::MAX] {
            assert_eq!(select(0, 0, bad), -1);
        }
        assert_eq!(select(7, 0, 1), 24);
        assert_eq!(select(7, 0, -1), 7);
        assert_eq!(select(7, 4, 0), 12);
        assert_eq!(select(0, 2, 1), 0);
    }
}

/// Grant, local removal, known identity, protected decision, matching
/// account and keys, explicit replacement. No contact data leaves Dart.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_link_v1(flags: u32) -> i32 {
    use conest_core::contacts::{LinkAction, LinkContact};
    if flags >= 64 {
        return -1;
    }
    let input = LinkContact {
        granted: flags & 1 != 0,
        removed: flags & 2 != 0,
        known: flags & 4 != 0,
        protected: flags & 8 != 0,
        same_identity: flags & 16 != 0,
        replace: flags & 32 != 0,
    };
    match input.resolve() {
        LinkAction::KeepLocal => 0,
        LinkAction::Import => 1,
        LinkAction::Conflict => 2,
        LinkAction::Merge => 3,
        LinkAction::Replace => 4,
    }
}

#[cfg(test)]
mod link_tests {
    #[test]
    fn preserves_local_refusal_before_any_replacement() {
        let plan = super::conest_contact_link_v1;
        for (flags, code) in [
            (1, 1),
            (3, 0),
            (5, 2),
            (21, 3),
            (53, 4),
            (55, 0),
            (61, 0),
            (64, -1),
        ] {
            assert_eq!(plan(flags), code);
        }
    }
}

/// Only local classifications and millisecond timestamps cross this boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_held_v1(
    review: i64,
    binding: i64,
    received_ms: i64,
    now_ms: i64,
) -> i64 {
    use conest_core::contacts::{Binding, HeldAction, Review, held_action};
    let review = match review {
        0 => Review::Unavailable,
        1 => Review::Pending,
        2 => Review::Approving,
        3 => Review::Active,
        _ => return -1,
    };
    let binding = match binding {
        0 => Binding::Legacy,
        1 => Binding::Draft,
        2 => Binding::Approved,
        3 => Binding::Mismatch,
        _ => return -1,
    };
    match held_action(review, binding, received_ms, now_ms) {
        HeldAction::Discard => 0,
        HeldAction::Hold => 1,
        HeldAction::Seal => 2,
        HeldAction::Replay => 3,
    }
}

#[cfg(test)]
mod held_tests {
    use super::conest_contact_held_v1 as select;

    #[test]
    fn approved_is_distinct_from_unknown_or_an_active_address_book_entry() {
        assert_eq!(select(1, 0, 0, 1), 1);
        assert_eq!(select(2, 1, 0, 1), 2);
        assert_eq!(select(3, 0, 0, 1), 0);
        assert_eq!(select(3, 2, 0, 1), 3);
        assert_eq!(select(3, 2, 0, 604_800_000), 0);
        for invalid in [i64::MIN, -1, 4, i64::MAX] {
            assert_eq!(select(invalid, 2, 0, 0), -1);
            assert_eq!(select(3, invalid, 0, 0), -1);
        }
    }
}

/// Counts describe the remaining inbox after expired records are removed.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_inbox_space_v1(
    total: i64,
    sender: i64,
    pending: i64,
    own: i64,
) -> i64 {
    use conest_core::contacts::{InboxSpace::*, inbox_space};
    if [total, sender, pending, own]
        .iter()
        .any(|n| !(0..=256).contains(n))
    {
        return -1;
    }
    match inbox_space(
        total as usize,
        sender as usize,
        pending as usize,
        own as usize,
    ) {
        Some(Append) => 0,
        Some(ReplaceSender) => 1,
        Some(ReplacePending) => 2,
        Some(Defer) => 3,
        None => -1,
    }
}

#[cfg(test)]
mod capacity_tests {
    use super::conest_contact_inbox_space_v1 as space;

    #[test]
    fn bounded_inbox_counts() {
        assert_eq!(space(-1, 0, 0, 0), -1);
        assert_eq!(space(1 << 32, 0, 0, 0), -1);
        assert_eq!(space(256, 64, 193, 0), -1);
        assert_eq!(space(255, 63, 1, 0), 0);
        assert_eq!(space(256, 64, 1, 1), 1);
        assert_eq!(space(256, 0, 1, 0), 2);
        assert_eq!(space(256, 0, 0, 0), 3);
    }
}

/// Flags record the existing account pin, new revocations and an earlier
/// restriction to revocations, respectively. No key material crosses FFI.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_roster_v1(current: i64, offered: i64, flags: i64) -> i64 {
    use conest_core::contacts::{RosterAction::*, roster_action};
    let (Ok(current), Ok(offered)) = (u32::try_from(current), u32::try_from(offered)) else {
        return -1;
    };
    if flags & !7 != 0 {
        return -1;
    }
    match roster_action(
        current,
        offered,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
    ) {
        Some(Ignore) => 0,
        Some(Update) => 1,
        Some(RevokeOnly) => 2,
        None => -1,
    }
}

#[cfg(test)]
mod roster_tests {
    use super::conest_contact_roster_v1 as action;

    #[test]
    fn roster_version_and_flags_never_wrap() {
        assert_eq!(action(-1, 1, 0), -1);
        assert_eq!(action(0, 1 << 32, 0), -1);
        assert_eq!(action(0, 1, 8), -1);
        assert_eq!(action(1, 1, 1), 0);
        assert_eq!(action(1, 2, 1), 1);
        assert_eq!(action(1, 2, 7), 2);
        assert_eq!(action(2, 1, 3), 2);
    }
}

/// Flags indicate the negotiated format, stamp, unchanged reply, end bit
/// and a matching local stamp's boundary (absent, more pages, terminal).
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_receipt_v1(offset: i64, count: i64, flags: i64) -> i64 {
    let (Ok(offset), Ok(count)) = (offset.try_into(), count.try_into()) else {
        return 0;
    };
    let remembered = match flags >> 4 {
        0 => None,
        1 => Some(false),
        2 => Some(true),
        _ => return 0,
    };
    i64::from(conest_core::contacts::receipt(
        offset,
        count,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
        flags & 8 != 0,
        remembered,
    ))
}

#[test]
fn receipt_rejects_mismatched_terminal_and_noncanonical_flags() {
    let accept = conest_contact_receipt_v1;
    assert_eq!(accept(0, 20, 0), 1);
    assert_eq!(accept(20, 0, 23), 1);
    assert_eq!(accept(20, 0, 47), 1);
    assert_eq!(accept(20, 0, 31), 0);
    assert_eq!(accept(20, 0, 63), 0);
    assert_eq!(accept(20, 0, -1), 0);
    assert_eq!(accept(65556, 1, 3), 0);
    assert_eq!(accept(0, 65536, 3), 0);
}

/// Low bit permits a page receipt. Remaining bits are the next offset.
/// -1 rejects a mismatched reservation, malformed state, or expired turn.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_turn_v1(
    now: i64,
    debit: i64,
    received: i64,
    offset: i64,
    reserved: i64,
    flags: i64,
) -> i64 {
    use conest_core::contacts::{Finish, finish};
    if !(0..16).contains(&flags) || received < -1 {
        return -1;
    }
    let (Ok(offset), Ok(reserved)) = (offset.try_into(), reserved.try_into()) else {
        return -1;
    };
    let kind = if flags & 2 != 0 {
        Finish::Page {
            end: flags & 4 != 0,
            deferred: flags & 8 != 0,
        }
    } else if flags < 2 && received == -1 {
        Finish::Handoff
    } else {
        return -1;
    };
    finish(
        now,
        debit,
        (received >= 0).then_some(received),
        offset,
        reserved,
        flags & 1 != 0,
        kind,
    )
    .map_or(-1, |plan| {
        i64::from(plan.offset) * 2 + i64::from(plan.remember)
    })
}

#[test]
fn no_receipt_for_a_handoff_or_a_deferred_page() {
    let finish = conest_contact_turn_v1;
    assert_eq!(finish(10, 10, -1, 20, 20, 1), 40);
    assert_eq!(finish(10, 10, -1, 20, 20, 3), 81);
    assert_eq!(finish(10, 10, -1, 20, 20, 11), 80);
    assert_eq!(finish(10, 10, -1, 20, 20, 5), -1);
    assert_eq!(finish(10, 10, -1, 20, 20, 16), -1);
    assert_eq!(finish(10, 10, -2, 20, 20, 3), -1);
    assert_eq!(finish(10, 10, -1, 20, 65556, 3), -1);
}

/// Bits 0..4 select revive, restart, retry, accept traffic and archive.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_lifecycle_v1(phase: u8, flags: u8, elapsed_us: i64) -> i32 {
    use conest_core::contacts::{Pairing, PairingPhase};
    let phase = match phase {
        0 => PairingPhase::Waiting,
        1 => PairingPhase::Active,
        2 => PairingPhase::Closed,
        _ => return -1,
    };
    let plan = Pairing {
        phase,
        removed: flags & 1 != 0,
        blocked: flags & 2 != 0,
        own: flags & 4 != 0,
        pinned: flags & 8 != 0,
        current: flags & 16 != 0,
        retired_id: flags & 32 != 0,
    }
    .plan(elapsed_us, flags & 64 != 0, flags & 128 != 0);
    i32::from(plan.revive)
        | (i32::from(plan.restart) << 1)
        | (i32::from(plan.retry) << 2)
        | (i32::from(plan.accept_traffic) << 3)
        | (i32::from(plan.archive) << 4)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_notice_v1(
    flags: u8,
    age_us: i64,
    since_reply_us: i64,
    window_us: i64,
) -> i32 {
    use conest_core::contacts::{Notice, notice};
    match notice(flags, age_us, since_reply_us, window_us) {
        Some(Notice::Skip) => 0,
        Some(Notice::Repeat) => 1,
        Some(Notice::Prune) => 2,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_invitation_v1(origin: u8, bits: u16) -> i32 {
    use conest_core::contacts::{Invitation::*, invitation};
    match invitation(origin, bits) {
        Some(Stale) => 0,
        Some(SelfInvite) => 1,
        Some(Duplicate) => 2,
        Some(OutsideGroup) => 3,
        Some(Reconnect) => 4,
        Some(Crossed) => 5,
        Some(Queue) => 6,
        Some(QueueForReview) => 7,
        Some(Accept) => 8,
        Some(AcceptForReview) => 9,
        Some(Decline) => 10,
        Some(Cancel) => 11,
        Some(Ignore) => 12,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_exchange_v1(response: u8, bits: u16) -> i32 {
    use conest_core::contacts::{Exchange::*, exchange};
    match exchange(response, bits) {
        Some(Ignore) => 0,
        Some(Request) => 1,
        Some(Answer) => 2,
        Some(Profile) => 3,
        Some(Implied) => 4,
        Some(Accepted) => 5,
        Some(Declined) => 6,
        None => -1,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_exchange_fields_v1(response: u8, bits: u16) -> i32 {
    if bits > 3 {
        return -1;
    }
    conest_core::contacts::exchange_fields(response, bits & 1 != 0, bits & 2 != 0)
        .map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_pending_requests_v1(count: u8, facts: u64) -> i32 {
    conest_core::contacts::pending_requests(count, facts).map_or(-1, |mask| mask as i32)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_route_v1(flags: u16) -> i32 {
    conest_core::contacts::route_update(flags).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_profile_v1(flags: u16, current: i64, incoming: i64) -> i32 {
    conest_core::contacts::profile_update(flags, current, incoming).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_heartbeat_v1(
    flags: u16,
    interval: i64,
    success: i64,
    attempt: i64,
) -> i32 {
    conest_core::contacts::heartbeat(flags, interval, success, attempt).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_presence_v1(flags: u8, success: i64, signal: i64) -> i32 {
    conest_core::contacts::presence(flags, success, signal).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_refresh_v1(flags: u8, age: i64) -> i32 {
    conest_core::contacts::refresh(flags, age).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_clock_v1(a: i64, b: i64, c: i64, x: i64, y: i64, z: i64) -> i64 {
    conest_core::contacts::clock_offset([a, b, c], [x, y, z])
}
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_cold_update_v1(previous: u8, delta: i64, minutes: i64) -> i32 {
    if previous > 1 {
        return -1;
    }
    i32::from(conest_core::contacts::cold_update(
        previous == 1,
        delta,
        minutes,
    ))
}
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_cold_route_v1(age: i64, remaining: i64, minutes: i64) -> i32 {
    conest_core::contacts::cold_route(age, remaining, minutes)
}
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_link_status_v1(
    flags: u8,
    success: i64,
    signal: i64,
    failure: i64,
) -> i32 {
    conest_core::contacts::link_status(flags, success, signal, failure).map_or(-1, i32::from)
}
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_link_report_v1(flags: u8, age: i64, prior: i64) -> i32 {
    conest_core::contacts::link_report(flags, age, prior).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_route_edit_v1(flags: u8, from: u64, to: u64) -> i32 {
    conest_core::contacts::route_edit(flags, from, to).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_refusal_time_v1(
    flags: u8,
    sent: i64,
    prior: i64,
    now: i64,
) -> i64 {
    conest_core::contacts::refusal_time(flags, sent, prior, now).unwrap_or(i64::MIN)
}
