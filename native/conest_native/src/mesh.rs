use conest_core::mesh::{BindingDelta, BudgetSlot, BudgetUse, Mode, Permission};

/// Two packed words carry a fixed-size authenticated route and the local
/// transaction state. The route and permission masks are independent.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_private_path_v1(
    flags: i64,
    slots: i64,
    elapsed_us: i64,
    bytes: i64,
) -> i64 {
    use conest_core::mesh::{PathAction, PrivatePath};
    let (0..=0x1ff_ffff, Ok(slots)) = (flags, u32::try_from(slots)) else {
        return 0;
    };
    let path = PrivatePath {
        members: slots as u16,
        authorized: (slots >> 16) as u16,
        phase: (flags & 3) as u8,
        state: ((flags >> 2) & 3) as u8,
        hops: ((flags >> 4) & 3) as u8,
        carrier: ((flags >> 6) & 3) as u8,
        local: ((flags >> 8) & 15) as u8,
        sender: ((flags >> 12) & 15) as u8,
        witnesses: ((flags >> 16) & 7) as u8,
        retained: (flags >> 19) as u8,
    };
    match path.decide(elapsed_us, bytes) {
        PathAction::Refuse => 0,
        PathAction::Probe => 1,
        PathAction::Answer => 2,
        PathAction::Return => 3,
        PathAction::Ready => 4,
        PathAction::Carry => 5,
        PathAction::Admit => 6,
    }
}

/// A local handoff receives only occupancy counts and verified facts.
/// Resource names and all connector handles remain inside the app.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_radio_session_v1(flags: i64, resources: i64, waiting: i64) -> i64 {
    use conest_core::mesh::{RadioAction, RadioSlot};
    let (0..=31, Ok(resources), Ok(waiting)) =
        (flags, u8::try_from(resources), u8::try_from(waiting))
    else {
        return 0;
    };
    let slot = RadioSlot {
        resources,
        waiting,
        held: flags & 1 != 0,
        uncertain: flags & 2 != 0,
    };
    match slot.decide(flags & 4 != 0, flags & 8 != 0, flags & 16 != 0) {
        RadioAction::Refuse => 0,
        RadioAction::Open => 1,
        RadioAction::Wait => 2,
        RadioAction::Release => 3,
        RadioAction::Handoff => 4,
        RadioAction::Quarantine => 5,
    }
}

/// Reuse = 0, vacant = 1, retire ordinal i = 2+i. Refusal and malformed
/// requests are distinct, and neither permits a new account allowance.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_budget_v1(
    occupied: i64,
    same_owner: i64,
    outstanding: i64,
    waiting: i64,
    spent: i64,
    throttled: i64,
) -> i64 {
    let (Ok(count), 0..=1, Ok(outstanding), Ok(waiting), Ok(spent), Ok(throttled)) = (
        u8::try_from(occupied),
        same_owner,
        u16::try_from(outstanding),
        u16::try_from(waiting),
        u16::try_from(spent),
        u16::try_from(throttled),
    ) else {
        return -2;
    };
    let usage = BudgetUse {
        outstanding,
        waiting,
        spent,
        throttled,
    };
    match usage.select(count, same_owner == 1) {
        Some(BudgetSlot::Reuse) => 0,
        Some(BudgetSlot::Vacant) => 1,
        Some(BudgetSlot::Retire(index)) => 2 + i64::from(index),
        Some(BudgetSlot::Refuse) => -1,
        None => -2,
    }
}

/// No selection = -1. Explicit off, merge and relay have stable wire codes
/// 0..=2. Unsupported imports never turn into legacy grants.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_owner_v1(flags: i64, choice: i64) -> i64 {
    if !(0..=31).contains(&flags) {
        return -2;
    }
    let choice = match choice {
        -1 => None,
        0 => Some(Mode::Off),
        1 => Some(Mode::Merge),
        2 => Some(Mode::Relay),
        _ => return -2,
    };
    let policy = Permission {
        current_link: flags & 1 != 0,
        supported: flags & 2 != 0,
        owner_present: flags & 4 != 0,
        owner_matches: flags & 8 != 0,
        keep_legacy: flags & 16 != 0,
    };
    match policy.resolve(choice) {
        Mode::Off => 0,
        Mode::Merge => 1,
        Mode::Relay => 2,
    }
}

/// -1 discards the report, -2 is a current report without a recent path.
/// Nonnegative results are the elapsed microseconds since the last signal.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_reach_v1(
    flags: i64,
    elapsed_us: i64,
    heard_seconds: i64,
    window_us: i64,
) -> i64 {
    use conest_core::mesh::{ReachEvidence, ReachReport};
    if !(0..=15).contains(&flags) {
        return -1;
    }
    let report = ReachReport {
        contacts_allowed: flags & 1 != 0,
        current_link: flags & 2 != 0,
        confirmed: flags & 4 != 0,
        same_pairing: flags & 8 != 0,
    };
    let heard = (heard_seconds != -1).then_some(heard_seconds);
    match report.evidence(elapsed_us, heard, window_us) {
        ReachEvidence::Discard => -1,
        ReachEvidence::Unheard => -2,
        ReachEvidence::Heard(age) => age,
    }
}

/// Direction and facts about a single locally verified account membership.
/// Returns -2 for unknown facts or directions.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_peer_v1(flags: i64, direction: i64) -> i64 {
    use conest_core::mesh::{ForwardPeer, ForwardSide};
    if !(0..=1023).contains(&flags) {
        return -2;
    }
    let side = match direction {
        0 => ForwardSide::Destination,
        1 => ForwardSide::Request,
        2 => ForwardSide::Reply,
        _ => return -2,
    };
    let peer = ForwardPeer {
        known: flags & 1 != 0,
        active: flags & 2 != 0,
        sibling: flags & 4 != 0,
        listed: flags & 8 != 0,
        revoked: flags & 16 != 0,
        removed: flags & 32 != 0,
        current_link: flags & 64 != 0,
        local_confirmed: flags & 128 != 0,
        sharing: flags & 256 != 0,
        consent: flags & 512 != 0,
    };
    i64::from(peer.allows(side))
}

/// Return the accepted monotonic minute or -1. Only counters and an
/// initial UTC phase are needed here. Endpoint identifiers stay local.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_ingress_v1(
    origin: i64,
    tick: i64,
    phase: i64,
    prior: i64,
    total: i64,
    endpoint: i64,
) -> i64 {
    conest_core::mesh::ingress_window(origin, tick, phase, prior, total, endpoint).unwrap_or(-1)
}

/// Previously enabled, disabled, inherited and same-link flags. Returns
/// the retained queue scope or -2 on inconsistent claims.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_withdraw_v1(flags: i64, withdrawn: i64) -> i64 {
    let (Ok(flags), Ok(withdrawn)) = (u8::try_from(flags), u8::try_from(withdrawn)) else {
        return -2;
    };
    conest_core::mesh::retained_grants(
        flags & 7,
        (flags >> 3) & 7,
        flags & 64 != 0,
        flags & 128 != 0,
        withdrawn,
    )
    .map_or(-2, i64::from)
}

/// One carrier bit and five equality or ownership facts. The caller retains
/// the session, credentials and any SDK incarnation token.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_session_v1(carrier: i64, facts: i64) -> i64 {
    let (Ok(carrier), 0..=31) = (u8::try_from(carrier), facts) else {
        return -2;
    };
    conest_core::mesh::SessionBinding {
        principal_matches: facts & 1 != 0,
        device_matches: facts & 2 != 0,
        login_matches: facts & 4 != 0,
        server_matches: facts & 8 != 0,
        sdk_owned: facts & 16 != 0,
    }
    .current(carrier)
    .map_or(-2, i64::from)
}

/// Three-bit change masks only. Never accept account or session material.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_retire_v1(
    presence: i64,
    principal: i64,
    device: i64,
    login: i64,
    server: i64,
    cursor: i64,
) -> i64 {
    let (Ok(presence), Ok(principal), Ok(device), Ok(login), Ok(server), Ok(cursor)) = (
        u8::try_from(presence),
        u8::try_from(principal),
        u8::try_from(device),
        u8::try_from(login),
        u8::try_from(server),
        u8::try_from(cursor),
    ) else {
        return -2;
    };
    BindingDelta {
        presence,
        principal,
        device,
        login,
        server,
        cursor,
    }
    .retire()
    .map_or(-2, i64::from)
}

/// Relative microseconds only. -1 rejects a malformed projection.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_turn_v1(
    gap: i64,
    elapsed: i64,
    tokens: f64,
    rest: i64,
    quota_wait: i64,
    window: i64,
    windows: i64,
    ahead: i64,
) -> i64 {
    conest_mesh_turn_v2(
        gap, elapsed, tokens, rest, quota_wait, window, windows, ahead, 1,
    )
}

/// Burst-aware projection, still entirely relative to the caller's clock.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_turn_v2(
    gap: i64,
    elapsed: i64,
    tokens: f64,
    rest: i64,
    quota_wait: i64,
    window: i64,
    windows: i64,
    ahead: i64,
    burst: i64,
) -> i64 {
    conest_core::mesh::Turn {
        gap,
        elapsed,
        tokens,
        rest,
        quota_wait,
        window,
        windows,
        ahead,
    }
    .wait_with_burst(burst)
    .unwrap_or(-1)
}

/// Return the request debit, a negated return size, or zero to park an
/// invalid frame. Only local comparisons and lengths cross this boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_forward_frame_v1(flags: i64, wire: i64, received: i64) -> i64 {
    use conest_core::mesh::{ForwardAdmission, ForwardFrame};
    let Ok(facts) = u8::try_from(flags) else {
        return 0;
    };
    let frame = ForwardFrame {
        sealed: facts & 1 != 0,
        supported: facts & 2 != 0,
        addressed: facts & 4 != 0,
        recipient_matches: facts & 8 != 0,
        to_sender: facts & 16 != 0,
        from_sender: facts & 32 != 0,
        return_endpoint: facts & 64 != 0,
        hints_empty: facts & 128 != 0,
    };
    match frame.admit(wire, received) {
        Some(ForwardAdmission::Request(debit)) => debit,
        Some(ForwardAdmission::Reply(size)) => -size,
        None => 0,
    }
}

/// Positive results carry the updated bytes, count at bit 32, and a
/// rollover bit at 48. Zero denies capacity, including malformed inputs.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_forward_v1(
    prior_day: i64,
    day: i64,
    count: i64,
    bytes: i64,
    size: i64,
    sender_pending: i64,
    total_pending: i64,
) -> i64 {
    conest_core::mesh::ForwardUsage::reserve(
        prior_day,
        day,
        count,
        bytes,
        size,
        sender_pending,
        total_pending,
    )
    .map_or(0, |row| {
        i64::from(row.bytes) | (i64::from(row.count) << 32) | (i64::from(row.rollover) << 48)
    })
}

/// Each gateway supplies a score word (flags in bits 0..4, unsigned tie
/// in the upper 32 bits) and a binary64 RTT. The output prefix contains
/// ranked ordinals. Return the elected ordinal, or -1 on invalid input.
///
/// # Safety
/// Caller lends exclusive access to an initialized, aligned array of
/// exactly `count * 2` u64 words until this call returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_mesh_gateway_v1(
    input: *mut u64,
    count: usize,
    current: i32,
) -> i32 {
    use conest_core::mesh::{CAPACITY, Gateway};
    const LIMIT: usize = CAPACITY as usize;
    if input.is_null()
        || !input.is_aligned()
        || !(1..=LIMIT).contains(&count)
        || !(-1..count as i32).contains(&current)
    {
        return -1;
    }
    // SAFETY: the caller lends exactly this bounded scratch array.
    let words = unsafe { std::slice::from_raw_parts_mut(input, count * 2) };
    let mut scores = [Gateway::default(); LIMIT];
    for (row, &[score, rtt]) in scores.iter_mut().zip(words.as_chunks::<2>().0) {
        if score as u32 > 31 {
            return -1;
        }
        *row = Gateway {
            flags: score as u8,
            rtt: f64::from_bits(rtt),
            tie: (score >> 32) as u32,
        };
    }
    let Some((order, elected)) = Gateway::rank(&scores[..count], usize::try_from(current).ok())
    else {
        return -1;
    };
    for (word, index) in words.iter_mut().zip(order) {
        *word = index as u64;
    }
    elected as i32
}

/// Change a running account's quota. Return the retained token credit or
/// -1 for invalid input. The first pair receives the retained unit count.
///
/// # Safety
/// `rows` must reference one scratch pair followed by `len` age/cost
/// pairs of aligned i64 values, exclusively writable for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_mesh_quota_change_v1(
    rows: *mut [i64; 2],
    len: usize,
    gap: i64,
    burst: i64,
    quota: i64,
    window: i64,
    tokens: f64,
) -> f64 {
    use conest_core::mesh::{MAX_PROJECTION, QuotaChange};
    if rows.is_null() || !rows.is_aligned() || len > MAX_PROJECTION {
        return -1.0;
    }
    // SAFETY: the caller owns this bounded scratch array for this call.
    let rows = unsafe { std::slice::from_raw_parts_mut(rows, len + 1) };
    let change = QuotaChange {
        gap,
        burst,
        quota,
        window,
        tokens,
    };
    let Some((spent, credit)) = change.carry(&rows[1..]) else {
        return -1.0;
    };
    rows[0][0] = spent;
    credit
}

/// Simulate a bounded batch without changing the caller's live budget.
/// Only relative times and token credit cross the boundary.
///
/// # Safety
/// `slots` must be a writable, aligned array of `quota` i64 values
/// exclusively owned by the caller for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_mesh_window_v1(
    slots: *mut i64,
    quota: usize,
    frames: usize,
    gap: i64,
    elapsed: i64,
    tokens: f64,
    rest: i64,
    window: i64,
    burst: i64,
) -> i64 {
    use conest_core::mesh::{FrameWindow, MAX_PROJECTION};
    if slots.is_null() || !slots.is_aligned() || !(1..=MAX_PROJECTION).contains(&quota) {
        return -1;
    }
    // SAFETY: the caller owns this bounded scratch array for this call.
    let releases = unsafe { std::slice::from_raw_parts_mut(slots, quota) };
    FrameWindow {
        gap,
        elapsed,
        tokens,
        rest,
        window,
        burst,
    }
    .wait(releases, frames)
    .unwrap_or(-1)
}

/// The low nibble selects the sessions to retire. The high nibble selects
/// surviving radios whose local chat preference should change.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_bindings_v1(
    presence: i64,
    principal: i64,
    endpoint: i64,
    network: i64,
    preferences: i64,
    cursor: i64,
) -> i64 {
    binding_mask(
        [presence, principal, endpoint, network, preferences, cursor],
        4,
    )
}

/// Six local sessions in the low bits and two in-place settings in the high bits.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_bindings_v2(
    presence: i64,
    principal: i64,
    endpoint: i64,
    network: i64,
    preferences: i64,
    cursor: i64,
) -> i64 {
    binding_mask(
        [presence, principal, endpoint, network, preferences, cursor],
        6,
    )
}

/// Eight sessions including Telegram and Discord, followed by two settings.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_bindings_v3(
    presence: i64,
    principal: i64,
    endpoint: i64,
    network: i64,
    preferences: i64,
    cursor: i64,
) -> i64 {
    binding_mask(
        [presence, principal, endpoint, network, preferences, cursor],
        8,
    )
}

fn binding_mask(inputs: [i64; 6], width: u32) -> i64 {
    let [
        Ok(presence),
        Ok(principal),
        Ok(endpoint),
        Ok(network),
        Ok(preferences),
        Ok(cursor),
    ] = inputs.map(u8::try_from)
    else {
        return -1;
    };
    let plan = match width {
        4 => conest_core::mesh::local_bindings,
        6 => conest_core::mesh::local_sessions,
        8 => conest_core::mesh::carrier_sessions,
        _ => return -1,
    };
    plan(presence, principal, endpoint, network, preferences, cursor)
        .map_or(-1, |(retire, prefs)| {
            i64::from(retire) | (i64::from(prefs) << width)
        })
}

/// The number of frames occupies the high bits. The two low bits are the
/// number of full-size chunks at the start of each group of three.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_layout_v1(
    length: i64,
    limit: i64,
    chunk: i64,
    full: i64,
    short: i64,
    quota: i64,
) -> i64 {
    conest_core::mesh::radio_layout(length, limit, chunk, full, short, quota)
        .map_or(-1, |(count, leading)| {
            (i64::from(count) << 2) | i64::from(leading)
        })
}

/// Forecast whole radio frames from relative waits and byte charges only.
///
/// # Safety
/// `rows` must reference `len` writable pairs of aligned i64 values
/// exclusively owned by the caller for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_mesh_bytes_v1(
    rows: *mut [i64; 2],
    len: usize,
    spent: usize,
    quota: i64,
    gap: i64,
    elapsed: i64,
    tokens: f64,
    rest: i64,
    window: i64,
    burst: i64,
) -> i64 {
    use conest_core::mesh::{FrameWindow, MAX_PROJECTION};
    if rows.is_null()
        || !rows.is_aligned()
        || spent > MAX_PROJECTION
        || !(1..=MAX_PROJECTION).contains(&len.saturating_sub(spent))
    {
        return -1;
    }
    // SAFETY: the caller owns this bounded scratch array for this call.
    let rows = unsafe { std::slice::from_raw_parts_mut(rows, len) };
    FrameWindow {
        gap,
        elapsed,
        tokens,
        rest,
        window,
        burst,
    }
    .byte_wait(quota, rows, spent)
    .unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn private_path_abi_rejects_noncanonical_words_and_reuse() {
        use super::conest_mesh_private_path_v1 as step;
        const SLOTS: i64 = 0x0007_0210;
        // A -> B -> C. At B, A asks, C answers, A spends.
        const PROBE: i64 = 0x1_0120;
        const REPLY: i64 = 0xb_2125;
        const CARRY: i64 = 0xb_012a;
        assert_eq!(step(PROBE, SLOTS, 0, 1), 1);
        assert_eq!(step(REPLY, SLOTS, 0, 1), 3);
        assert_eq!(step(CARRY, SLOTS, 0, 1), 5);
        for flags in [
            PROBE | (1 << 25),
            -1,
            PROBE | (32 << 19),
            REPLY | 8,
            CARRY | 4,
        ] {
            assert_eq!(step(flags, SLOTS, 0, 1), 0);
        }
        for slots in [SLOTS | (1 << 32), SLOTS | (1 << 12), SLOTS ^ (1 << 16), -1] {
            assert_eq!(step(PROBE, slots, 0, 1), 0);
        }
    }

    #[test]
    fn radio_actions_reject_invalid_counts_and_uncertain_owners() {
        let next = conest_mesh_radio_session_v1;
        assert_eq!(next(0, 0, 0), 1);
        assert_eq!(next(1, 16, 2), 2);
        assert_eq!(next(29, 1, 0), 3);
        assert_eq!(next(29, 1, 1), 4);
        assert_eq!(next(13, 1, 1), 5);
        for flags in [-1, 2, 3, 5, 9, 17, 21, 31, 32, i64::MAX] {
            assert_eq!(next(flags, 1, 1), 0);
        }
        for count in [-1, 17, 256, i64::MAX] {
            assert_eq!(next(0, count, 0), 0);
            assert_eq!(next(29, 1, count), 0);
        }
    }

    #[test]
    fn reach_needs_each_verified_fact_and_a_valid_clock() {
        let check = conest_mesh_reach_v1;
        for flags in -1..=31 {
            let heard = check(flags, 1, 2, 2_000_001);
            let missing = check(flags, 1, -1, 2_000_001);
            assert_eq!(heard, if flags == 15 { 2_000_001 } else { -1 });
            assert_eq!(missing, if flags == 15 { -2 } else { -1 });
        }
        assert_eq!(check(15, 2, 2, 2_000_001), -2);
        assert_eq!(check(15, 0, -2, 1), -1);
        assert_eq!(check(15, 0, i64::MAX, 1), -1);
        assert_eq!(check(15, i64::MIN, 0, 1), -1);
    }

    #[test]
    fn quota_change_only_publishes_a_complete_bounded_plan() {
        let change = conest_mesh_quota_change_v1;
        let mut rows = [[-1, 0], [100, 4], [10, 2], [0, 1]];
        let ptr = rows.as_mut_ptr();
        // SAFETY: the oversized length is rejected before slicing. Other
        // requests borrow exactly one scratch pair and three input rows.
        unsafe {
            assert_eq!(change(ptr, usize::MAX, 20, 3, 4, 100, 5.0), -1.0);
            assert_eq!(change(ptr, 3, 20, 3, 4, 100, f64::NAN), -1.0);
            assert_eq!(change(ptr, 3, 20, 0, 4, 100, 5.0), -1.0);
            assert_eq!(change(ptr, 3, 20, 3, 4, 0, 5.0), -1.0);
            assert_eq!(rows[0][0], -1);
            assert_eq!(change(ptr, 3, 20, 3, 4, 100, 5.0), 1.5);
            assert_eq!(rows, [[3, 0], [100, 4], [10, 2], [0, 1]]);
        }
    }

    #[test]
    fn peer_abi_distinguishes_ordinary_and_private_consent() {
        let allows = conest_mesh_peer_v1;
        assert_eq!(allows(515, 1), 1);
        assert_eq!(allows(523, 1), 0);
        assert_eq!(allows(463, 1), 1);
        assert_eq!(allows(463, 2), 0);
        assert_eq!(allows(975, 2), 1);
        assert_eq!(allows(1024, 0), -2);
        assert_eq!(allows(1, -1), -2);
        assert_eq!(allows(0, 3), -2);
    }

    #[test]
    fn ingress_abi_never_truncates_counts_or_uses_negative_elapsed_time() {
        let admit = conest_mesh_ingress_v1;
        assert_eq!(admit(0, 0, 0, 0, 599, 59), 0);
        assert_eq!(admit(0, 60_000_000, 0, 0, 600, 60), 1);
        assert_eq!(admit(4, 3, 0, 0, 20, 2), -1);
        assert_eq!(admit(0, 0, 0, 0, 1 << 32, 0), -1);
        assert_eq!(admit(0, 0, 0, 0, 600, 1 << 32), -1);
    }

    #[test]
    fn withdrawal_abi_rejects_ambiguous_permissions() {
        let keep = conest_mesh_withdraw_v1;
        assert_eq!(keep(192, 1), 14);
        assert_eq!(keep(128 + 7, 4), 3);
        assert_eq!(keep(64, 1), 0);
        for (flags, removed) in [(9, 1), (256, 1), (192, 257), (192, -1), (-1, 4)] {
            assert_eq!(keep(flags, removed), -2);
        }
    }

    #[test]
    fn frame_abi_checks_every_role_and_rejects_oversized_lengths() {
        let frame = conest_mesh_forward_frame_v1;
        for flags in 0..=255 {
            let expected = match flags {
                47 | 111 | 175 | 239 => 64,
                207 => -64,
                _ => 0,
            };
            assert_eq!(frame(flags, 64, 0), expected, "facts={flags}");
        }
        assert_eq!(frame(47, 42, 43), 43);
        assert_eq!(frame(47, 65_536, 42), 65_536);
        assert_eq!(frame(47, 65_537, 42), 0);
        assert_eq!(frame(47, 42, 65_537), 0);
        assert_eq!(frame(207, 42, 1), 0);
        assert_eq!(frame(47 + 256, 42, 0), 0);
        assert_eq!(frame(47 - 256, 42, 0), 0);
        assert_eq!(frame(47, 1 << 32, 1), 0);
    }

    #[test]
    fn forwarding_abi_never_truncates_counts_or_recovers_invalid_rows() {
        let reserve = conest_mesh_forward_v1;
        assert_eq!(reserve(2, 2, 3, 200, 40, 1, 2), (4 << 32) | 240);
        assert_eq!(
            reserve(2, 3, 500, 500, 40, 1, 2),
            (1 << 48) | (1 << 32) | 40
        );
        assert_eq!(reserve(2, 1, 0, 0, 1, 0, 0), 0);
        assert_eq!(reserve(2, 3, i64::MAX, i64::MAX, 1, 0, 0), 0);
        assert_eq!(reserve(2, 3, 0, 0, i64::MAX, 0, 0), 0);
        assert_eq!(reserve(2, 3, 0, 0, 1, 0, -1), 0);
    }

    #[test]
    fn gateway_requires_legal_flags_and_preserves_unsigned_ties() {
        let mut words = [u64::from(u32::MAX) << 32, 0, 1 << 32, 0, 0, 0];
        let call = |rows: &mut [u64], current| unsafe {
            conest_mesh_gateway_v1(rows.as_mut_ptr(), rows.len() / 2, current)
        };
        assert_eq!(call(&mut words, 3), -1);
        assert_eq!(call(&mut words, -2), -1);
        assert_eq!(call(&mut words, -1), 2);
        assert_eq!(&words[..3], &[2, 1, 0]);
        assert_eq!(call(&mut [32, 0], -1), -1);
        assert_eq!(call(&mut [0; 34], -1), -1);
        assert_eq!(
            unsafe { conest_mesh_gateway_v1(std::ptr::null_mut(), 1, -1) },
            -1
        );
    }

    #[test]
    fn bot_slots_cannot_alias_preferences_on_any_binding_abi() {
        let plan = conest_mesh_bindings_v3;
        assert_eq!(plan(0, 64, 128, 0, 3, 8), 960);
        assert_eq!(plan(128, 16, 1, 32, 3, 8), 689);
        assert_eq!(plan(0, 256, 0, 0, 0, 0), -1);
        assert_eq!(plan(0, 0, -1, 0, 0, 0), -1);
        assert_eq!(plan(0, 0, 0, 128, 0, 0), -1);
        for older in [conest_mesh_bindings_v1, conest_mesh_bindings_v2] {
            assert_eq!(older(0, 64, 0, 0, 3, 8), -1);
            assert_eq!(older(0, 0, 128, 0, 3, 8), -1);
        }
    }

    #[test]
    fn extended_binding_masks_remain_distinct_from_legacy_slots() {
        let plan = conest_mesh_bindings_v2;
        assert_eq!(plan(16, 0, 0, 32, 3, 8), 240);
        assert_eq!(plan(0, 18, 0, 0, 3, 8), 82);
        assert_eq!(plan(0, 0, 0, 16, 0, 0), -1);
        assert_eq!(plan(0, 0, 0, 288, 0, 0), -1);
        assert_eq!(plan(-1, 0, 0, 0, 0, 0), -1);
        assert_eq!(conest_mesh_bindings_v1(16, 0, 0, 32, 3, 8), -1);
    }

    #[test]
    fn binding_masks_reject_unknown_facts_without_truncating() {
        let plan = conest_mesh_bindings_v1;
        assert_eq!(plan(0, 0, 0, 0, 3, 8), 48);
        assert_eq!(plan(0, 1, 0, 8, 3, 8), 41);
        assert_eq!(plan(0, 257, 0, 8, 3, 8), -1);
        assert_eq!(plan(0, 0, 0, 0, 0, -1), -1);
        assert_eq!(plan(0, 0, 0, 2, 0, 0), -1);
    }

    #[test]
    fn radio_layout_retains_wire_frame_bounds() {
        let choose = |len, quota| conest_mesh_layout_v1(len, 4096, 102, 152, 148, quota);
        assert_eq!(choose(4096, 450), 165);
        assert_eq!(choose(4096, 452), 166);
        assert_eq!(choose(4096, 456), 167);
        assert_eq!(choose(102, 450), 7);
        assert_eq!(choose(4097, 450), -1);
        assert_eq!(choose(4096, 0), -1);
    }

    #[test]
    fn byte_window_checks_the_frame_bound_before_touching_rows() {
        let mut rows = [[60, 10], [0, 6], [0, 6], [0, 6]];
        let call = |ptr, len, spent| unsafe {
            conest_mesh_bytes_v1(ptr, len, spent, 10, 0, 0, 1.0, 0, 60, 1)
        };
        assert_eq!(call(std::ptr::null_mut(), 4, 1), -1);
        assert_eq!(call(rows.as_mut_ptr(), 4, 5), -1);
        assert_eq!(call(rows.as_mut_ptr(), 4, 4), -1);
        assert_eq!(call(rows.as_mut_ptr(), 4098, 1), -1);
        assert_eq!(call(rows.as_mut_ptr(), 4098, 4097), -1);
        assert_eq!(rows, [[60, 10], [0, 6], [0, 6], [0, 6]]);
        assert_eq!(call(rows.as_mut_ptr(), 4, 1), 180);
        assert_eq!(rows, [[60, 10], [120, 6], [180, 6], [240, 6]]);
    }

    #[test]
    fn window_needs_bounded_ordered_relative_expiries() {
        let mut slots = [0_i64, 40, 50];
        let call = |ptr, len, count| unsafe {
            conest_mesh_window_v1(ptr, len, count, 10, 0, 0.5, 0, 60, 2)
        };
        assert_eq!(call(std::ptr::null_mut(), 3, 1), -1);
        assert_eq!(call(slots.as_mut_ptr(), 0, 1), -1);
        assert_eq!(call(slots.as_mut_ptr(), 4097, 1), -1);
        assert_eq!(call(slots.as_mut_ptr(), 3, 4097), -1);
        assert_eq!(slots, [0, 40, 50]);
        assert_eq!(call(slots.as_mut_ptr(), 3, 4), 65);
        assert_eq!(slots, [125, 100, 110]);
    }

    #[test]
    fn session_uses_only_one_live_carrier_and_known_facts() {
        use super::conest_mesh_session_v1 as active;
        assert_eq!(active(1, 7), 1);
        assert_eq!(active(4, 7), 0);
        assert_eq!(active(2, 11), 0);
        assert_eq!(active(2, 27), 1);
        for (carrier, facts) in [(0, 15), (3, 15), (4, 31), (257, 15), (1, -1), (2, 32)] {
            assert_eq!(active(carrier, facts), -2);
        }
    }

    #[test]
    fn burst_abi_keeps_v1_single_token_and_rejects_bad_capacity() {
        use super::conest_mesh_turn_v2 as wait;
        assert_eq!(
            super::conest_mesh_turn_v1(100, 25, 2.25, 0, 0, 0, 0, 2),
            200
        );
        assert_eq!(wait(100, 25, 2.25, 0, 0, 0, 0, 2, 4), 50);
        assert_eq!(wait(100, 25, 2.25, 0, 0, 0, 0, 2, 0), -1);
        assert_eq!(wait(100, 25, 2.25, 0, 0, 0, 0, 2, -1), -1);
    }

    #[test]
    fn quota_pacing_and_bounded_turns() {
        use super::conest_mesh_turn_v1 as wait;
        assert_eq!(wait(100, 25, 0.25, 0, 0, 0, 0, 1), 150);
        assert_eq!(wait(100, -25, 0.25, 25, 0, 10, 3, 0), 155);
        assert_eq!(wait(100, 25, f64::INFINITY, 0, 0, 0, 0, 0), -1);
        assert_eq!(wait(100, 25, 0.0, 0, 0, 10, -1, 0), -1);
    }

    #[test]
    fn restoration_is_scoped_to_the_actual_provider_change() {
        assert_eq!(conest_mesh_retire_v1(0, 0, 0, 0, 1, 7), 0);
        assert_eq!(conest_mesh_retire_v1(0, 0, 0, 2, 5, 0), 6);
        for bad in [-1, 8, 256, i64::MAX] {
            assert_eq!(conest_mesh_retire_v1(0, bad, 0, 0, 0, 0), -2);
        }
    }

    #[test]
    fn rejects_foreign_modes_and_grants_only_current_owner() {
        assert_eq!(conest_mesh_owner_v1(31, -1), 1);
        assert_eq!(conest_mesh_owner_v1(15, 2), 2);
        for bit in [1, 2, 4, 8] {
            assert_eq!(conest_mesh_owner_v1(31 ^ bit, 2), 0);
        }
        for (flags, code) in [(-1, 0), (32, -1), (31, 3), (0, -2)] {
            assert_eq!(conest_mesh_owner_v1(flags, code), -2);
        }
    }

    #[test]
    fn rejects_malformed_budget_states_before_truncating() {
        for bad in [-1, 65536, i64::MAX] {
            assert_eq!(conest_mesh_budget_v1(16, 0, 0, 0, bad, 0), -2);
            assert_eq!(conest_mesh_budget_v1(bad, 1, 0, 0, 0, 0), -2);
        }
        assert_eq!(conest_mesh_budget_v1(16, 0, 1, 2, 4, 8), 6);
        assert_eq!(conest_mesh_budget_v1(16, 0, 1, 2, 4, 65528), -1);
        assert_eq!(conest_mesh_budget_v1(16, 2, 0, 0, 0, 0), -2);
        assert_eq!(conest_mesh_budget_v1(1, 1, 0, 0, 0, 0), 0);
    }
}
