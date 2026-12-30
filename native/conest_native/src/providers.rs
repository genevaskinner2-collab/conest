use conest_core::providers::{Submission, plan};

/// Exact XMPP object size including all tags, or zero to refuse this copy.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_xmpp_v1(
    size: i64,
    block: i64,
    count: i64,
    advertised: i64,
    occupied: i64,
    remaining_ms: i64,
) -> i64 {
    let [
        Ok(size),
        Ok(block),
        Ok(count),
        Ok(advertised),
        Ok(occupied),
        Ok(left),
    ] = [size, block, count, advertised, occupied, remaining_ms].map(u64::try_from)
    else {
        return 0;
    };
    conest_core::providers::xmpp_bytes(size, block, count, advertised, occupied, left).unwrap_or(0)
        as i64
}

#[test]
fn xmpp_slot_accepts_only_positive_bounded_service_offers() {
    let size = conest_provider_xmpp_v1;
    assert_eq!(size(1, 131_072, 1, 17, 15, 900_000), 17);
    assert_eq!(size(131_073, 131_072, 2, 131_105, 0, 1), 131_105);
    assert_eq!(size(1, 131_072, 1, -1, 0, 1), 0);
    assert_eq!(size(1, 131_072, 1, 17, -1, 1), 0);
    assert_eq!(size(1, 131_072, 1, 17, 0, -1), 0);
}

/// Milliseconds left in a previously admitted command, or zero to stop.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_attempt_v1(
    opened_ms: i64,
    observed_ms: i64,
    now_ms: i64,
    timeout_ms: i64,
) -> i64 {
    if opened_ms < 0 || observed_ms < 0 || now_ms < 0 || timeout_ms < 0 {
        return 0;
    }
    i64::from(conest_core::providers::attempt_left(
        opened_ms as u64,
        observed_ms as u64,
        now_ms as u64,
        timeout_ms as u64,
    ))
}

#[test]
fn invalid_handoff_timestamps_cannot_open_an_attempt() {
    let left = conest_provider_attempt_v1;
    assert_eq!(left(2, 3, 5, 6), 3);
    assert_eq!(left(-1, 1, 1, 4), 0);
    assert_eq!(left(0, -1, 1, 4), 0);
    assert_eq!(left(0, 0, -1, 4), 0);
    assert_eq!(left(0, 0, 0, -1), 0);
    assert_eq!(left(1, 1, 1, i64::MAX), 0);
    assert_eq!(left(i64::MAX - 1, i64::MAX, i64::MAX, 2), 1);
}

/// Zero rejects the event. Otherwise return the next phase plus one.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_session_v1(
    phase: i64,
    event: i64,
    observed_ms: i64,
    now_ms: i64,
    deadline_ms: i64,
) -> i64 {
    use conest_core::providers::{ReadEvent::*, ReadPhase::*};
    let phase = match phase {
        0 => Pending,
        1 => Reading,
        2 => Cancelled,
        3 => Received,
        _ => return 0,
    };
    let event = match event {
        0 => Claim,
        1 => Release,
        2 => Cancel,
        3 => Check,
        4 => Commit,
        5 => Receipt,
        _ => return 0,
    };
    if observed_ms < 0 || now_ms < 0 || deadline_ms < 0 {
        return 0;
    }
    phase
        .advance(event, observed_ms as u64, now_ms as u64, deadline_ms as u64)
        .map_or(0, |next| next as i64 + 1)
}

#[test]
fn session_events_validate_the_wire_range_before_narrowing() {
    let step = conest_provider_session_v1;
    assert_eq!(step(0, 0, 0, 0, 0), 2);
    assert_eq!(step(1, 1, 0, 0, 0), 1);
    assert_eq!(step(1, 2, 0, 0, 0), 3);
    assert_eq!(step(1, 3, 0, 0, 1), 2);
    assert_eq!(step(1, 4, 0, 1, 2), 4);
    assert_eq!(step(3, 5, 1, 1, 2), 4);
    for bad in [-1, 6, 257, i64::MAX] {
        assert_eq!(step(bad, 4, 0, 1, 2), 0);
        assert_eq!(step(1, bad, 0, 1, 2), 0);
    }
    assert_eq!(step(1, 4, 0, 1, -1), 0);
    assert_eq!(step(1, 4, -1, 1, 2), 0);
    assert_eq!(step(1, 4, 0, -1, 2), 0);
    assert_eq!(step(1, 4, 0, 2, 2), 0);
    assert_eq!(step(3, 5, 2, 1, 3), 0);
}

/// Low two bits encode the next review, upper bits the time left in ms.
/// Zero means invalid or revoked. A live wait never authorizes another call.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_mail_v1(
    flags: i64,
    plain_bytes: i64,
    other_requests: i64,
    elapsed_ms: i64,
    remaining_ms: i64,
) -> i64 {
    if !(0..=63).contains(&flags)
        || plain_bytes <= 0
        || other_requests < 0
        || elapsed_ms < 0
        || remaining_ms < 0
        || (flags & 32 == 0 && remaining_ms != 0)
    {
        return 0;
    }
    let copy = conest_core::providers::MailCopy {
        receiver: flags & 1 != 0,
        requested: flags & 2 != 0,
        announced: flags & 4 != 0,
        active: flags & 8 != 0,
        attempted: flags & 16 != 0,
    };
    copy.review(
        plain_bytes as u64,
        other_requests as u64,
        elapsed_ms as u64,
        (flags & 32 != 0).then_some(remaining_ms as u64),
    )
    .map_or(0, |(action, left)| (i64::from(left) << 2) | action as i64)
}

#[test]
fn mail_review_rejects_bad_inputs_and_unrequested_sends() {
    let review = conest_provider_mail_v1;
    assert_eq!(review(1, 131_072, 15, 0, 0), (900_000 << 2) | 1);
    assert_eq!(review(34, 1, 0, 1, 1), 6);
    assert_eq!(review(39, 1, 0, 1, 1), 7);
    assert_eq!(review(50, 1, 0, 1, 1), 4);
    for flags in [-1, 0, 1, 2, 3, 32, 36, 64, 290, i64::MAX] {
        assert_eq!(review(flags, 1, 0, 0, 1), 0);
    }
    assert_eq!(review(34, -1, 0, 0, 1), 0);
    assert_eq!(review(34, 1, -1, 0, 1), 0);
    assert_eq!(review(34, 1, 0, -1, 1), 0);
    assert_eq!(review(34, 1, 0, 0, -1), 0);
    assert_eq!(review(34, 1, 0, 0, 0), 0);
}

/// The caller pins the read secret, server and recipient. The grant's
/// remaining lifetime is optional for legacy relay announcements only.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_read_v1(flags: i64, remaining_ms: i64, pause_us: i64) -> i64 {
    if !(0..=7).contains(&flags) || pause_us < 0 || (flags & 4 == 0 && remaining_ms != 0) {
        return 0;
    }
    conest_core::providers::read_window(
        flags & 1 != 0,
        flags & 2 != 0,
        (flags & 4 != 0).then_some(remaining_ms),
        pause_us as u64,
    ) as i64
}

#[test]
fn read_windows_reject_invalid_flags_and_unrepresentable_waits() {
    let plan = conest_provider_read_v1;
    assert_eq!(plan(1, 0, 0), 1);
    assert_eq!(plan(1, 0, 1), 2);
    assert_eq!(plan(7, 1, 1), 3);
    assert_eq!(plan(7, 2, 1), 4);
    for flags in [-1, 0, 2, 4, 6, 8, 257, i64::MAX] {
        assert_eq!(plan(flags, 0, 0), 0);
    }
    assert_eq!(plan(1, 1, 0), 0);
    assert_eq!(plan(3, -1, 1), 0);
    assert_eq!(plan(7, -1, 1), 0);
    assert_eq!(plan(7, 1, -1), 0);
}

/// Only public numeric limits cross the host boundary. Zero denies a
/// mutation. The selected registration is kept by the relay client.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_mutation_us_v1(
    scope: i64,
    expiry_us: i64,
    now_us: i64,
    requested_us: i64,
) -> i64 {
    let Ok(scope) = u8::try_from(scope) else {
        return 0;
    };
    if expiry_us <= 0 || now_us < 0 || requested_us <= 0 {
        return 0;
    }
    conest_core::providers::mutation_window_us(
        scope,
        expiry_us as u64,
        now_us as u64,
        requested_us as u64,
    )
    .unwrap_or(0) as i64
}

#[test]
fn mutation_window_refuses_truncation_and_invalid_clocks() {
    use conest_provider_mutation_us_v1 as window;
    assert_eq!(window(1, 10, 0, 100), 0);
    assert_eq!(window(2, 10000, 9001, 2000), 999);
    assert_eq!(window(15, 10000, 8000, 999), 999);
    for invalid in [-1, 258, i64::MAX] {
        assert_eq!(window(invalid, 10, 9, 2000), 0);
    }
    assert_eq!(window(2, 10, -1, 100), 0);
    assert_eq!(window(2, 10, 0, -1), 0);
    assert_eq!(window(2, -1, 0, 100), 0);
    assert_eq!(window(2, 10, 10, 100), 0);
}

/// Bounded by two authenticated replicas. The common per-offer window
/// further limits this result by the largest sealed piece.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_recovery_v1(available: i64, ready: i64, flags: i64) -> i64 {
    if !(1..=2).contains(&available)
        || !(0..=available).contains(&ready)
        || !(0..=3).contains(&flags)
    {
        return 0;
    }
    i64::from(conest_core::providers::recovery_slots(
        available as u8,
        ready as u8,
        flags & 1 != 0,
        flags & 2 != 0,
    ))
}

#[test]
fn overlapping_reads_require_a_fresh_replica_and_energy() {
    let plan = conest_provider_recovery_v1;
    assert_eq!(plan(1, 1, 3), 2);
    assert_eq!(plan(1, 1, 2), 1);
    assert_eq!(plan(2, 2, 1), 1);
    assert_eq!(plan(2, 2, 2), 2);
    for (available, ready, flags) in [(0, 0, 0), (1, 2, 3), (2, 0, 3), (2, 2, 4), (257, 1, 3)] {
        assert_eq!(plan(available, ready, flags), 0);
    }
}

/// Only timing and operation state cross this boundary. Host, pin and
/// registration credentials stay with the initiating profile.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_registration_v1(
    flags: i64,
    remaining_us: i64,
    elapsed_us: i64,
) -> i64 {
    if !(0..=15).contains(&flags) || flags & 3 == 2 || flags & 12 == 8 {
        return -1;
    }
    conest_core::providers::registration(
        (flags & 1 != 0).then_some(remaining_us),
        (flags & 2 != 0).then_some(elapsed_us),
        flags & 4 != 0,
        flags & 8 != 0,
    ) as i64
}

#[test]
fn registration_rejects_bad_flags_without_starting_work() {
    use conest_provider_registration_v1 as plan;
    assert_eq!(plan(0, 0, 0), 1);
    assert_eq!(plan(12, 0, 0), 2);
    assert_eq!(plan(4, 0, 0), 3);
    assert_eq!(plan(5, 0, 0), 0);
    assert_eq!(plan(3, -1, 0), 0);
    for flags in [-1, 2, 8, 9, 16, i64::MAX] {
        assert_eq!(plan(flags, 0, 0), -1);
    }
}

fn pack_pair(pair: Option<(u32, Option<u32>)>) -> i64 {
    pair.map_or(0, |(first, second)| {
        i64::from(first + 1) | (second.map_or(0, |i| i64::from(i + 1)) << 32)
    })
}

/// One-based indices of the primary (low word) and the fallback (high
/// word). Zero means absent. The preferred input is zero-based or -1.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_pair_v1(count: i64, preferred: i64, failures: i64) -> i64 {
    if !(1..=i64::from(i32::MAX)).contains(&count)
        || !(-1..count).contains(&preferred)
        || failures < 0
    {
        return 0;
    }
    pack_pair(conest_core::providers::relay_pair(
        count as u32,
        u32::try_from(preferred).ok(),
        failures as u64,
    ))
}

/// The same result encoding as v1. Bit i denotes a shared local route.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_pair_v2(count: i64, shared: i64, failures: i64) -> i64 {
    if !(1..=63).contains(&count) || shared < 0 || failures < 0 {
        return 0;
    }
    pack_pair(conest_core::providers::shared_pair(
        count as u32,
        shared as u64,
        failures as u64,
    ))
}

/// Server masks contain only authenticated, locally enabled candidates.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_destinations_v1(
    count: i64,
    shared: i64,
    aliases: i64,
    failures: i64,
) -> i64 {
    if !(1..=63).contains(&count) || shared < 0 || aliases < 0 || failures < 0 {
        return 0;
    }
    pack_pair(conest_core::providers::relay_destinations(
        count as u32,
        shared as u64,
        aliases as u64,
        failures as u64,
    ))
}

/// A negative-one alias mask selects address rotation within one server.
/// Saved bits can rank existing candidates but never add a destination.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_resume_pair_v1(
    count: i64,
    shared: i64,
    reusable: i64,
    aliases: i64,
    failures: i64,
) -> i64 {
    if !(1..=63).contains(&count) || shared < 0 || reusable < 0 || aliases < -1 || failures < 0 {
        return 0;
    }
    pack_pair(conest_core::providers::resume_pair(
        count as u32,
        shared as u64,
        reusable as u64,
        (aliases >= 0).then_some(aliases as u64),
        failures as u64,
    ))
}

#[cfg(test)]
mod pair_tests {
    use super::conest_provider_pair_v1 as pair;

    #[test]
    fn saved_destinations_must_already_be_present() {
        use super::conest_provider_resume_pair_v1 as select;
        assert_eq!(select(5, 0, 8, 0, 0), (1 << 32) | 4);
        assert_eq!(select(5, 6, 12, -1, 0), (2 << 32) | 3);
        assert_eq!(select(4, 8, 4, -1, 0), (3 << 32) | 4);
        for args in [
            (64, 0, 0, 0, 0),
            (1, 0, 2, 0, 0),
            (4, 0, 0, 16, 0),
            (4, 16, 0, 0, 0),
            (4, 0, 0, -2, 0),
            (1, 0, 0, 0, -1),
        ] {
            assert_eq!(select(args.0, args.1, args.2, args.3, args.4), 0);
        }
    }

    #[test]
    fn retry_masks_must_describe_only_supplied_servers() {
        use super::conest_provider_destinations_v1 as select;
        assert_eq!(select(5, 0, 0, 1), (4 << 32) | 3);
        assert_eq!(select(5, 0, 2, 1), (2 << 32) | 1);
        assert_eq!(select(5, 4, 0, 1), (3 << 32) | 2);
        for args in [
            (0, 0, 0, 0),
            (1, 0, 2, 0),
            (2, 4, 1, 0),
            (63, 1, -1, 1),
            (4, 0, 1, -1),
        ] {
            assert_eq!(select(args.0, args.1, args.2, args.3), 0);
        }
    }
    #[test]
    fn shared_route_masks_do_not_create_candidates() {
        use super::conest_provider_pair_v2 as select;
        assert_eq!(select(3, 6, 0), 3 << 32 | 2);
        assert_eq!(select(3, 6, 2), 2 << 32 | 1);
        assert_eq!(select(63, 1 << 62, 0), 1 << 32 | 63);
        for (n, mask, k) in [(0, 0, 0), (3, 8, 0), (64, 1, 0), (2, -1, 0), (1, 1, -1)] {
            assert_eq!(select(n, mask, k), 0);
        }
    }

    #[test]
    fn targets_are_bounded_by_the_supplied_registry() {
        assert_eq!(pair(1, -1, 0), 1);
        assert_eq!(pair(3, 2, 0), 1 << 32 | 3);
        assert_eq!(pair(3, 2, 1), 3 << 32 | 1);
        assert_eq!(pair(3, 2, 2), 3 << 32 | 2);
        for (n, p, k) in [
            (0, -1, 0),
            (1, 1, 0),
            (2, -2, 0),
            (2, 0, -1),
            (i64::MAX, 0, 0),
        ] {
            assert_eq!(pair(n, p, k), 0);
        }
    }
}

/// Low word is the next durable prefix, high word is the number of blocks
/// that may be prepared for an authenticated availability query.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_prefix_v1(
    bytes: i64,
    block: i64,
    count: i64,
    index: i64,
    saved: i64,
) -> i64 {
    let (Ok(bytes), Ok(block), Ok(count), Ok(index), Ok(saved)) = (
        u64::try_from(bytes),
        u32::try_from(block),
        u32::try_from(count),
        u32::try_from(index),
        u32::try_from(saved),
    ) else {
        return -1;
    };
    match conest_core::providers::relay_prefix(bytes, block, count, index, saved) {
        Some((next, batch)) => i64::from(next) | i64::from(batch) << 32,
        None => -1,
    }
}

#[test]
fn partial_uploads_reject_negative_and_truncated_positions() {
    use conest_provider_prefix_v1 as step;
    const BLOCK: i64 = 128 * 1024;
    assert_eq!(step(BLOCK * 65, BLOCK, 65, 0, 0), 64);
    assert_eq!(step(BLOCK * 65, BLOCK, 65, 0, 64), 8 << 32);
    assert_eq!(step(BLOCK * 65, BLOCK, 65, 63, 64), 1 << 32);
    assert_eq!(step(BLOCK * 65, BLOCK, 65, 64, 64), 0);
    for bad in [-1, i64::MAX, 1 << 32] {
        assert_eq!(step(bad, BLOCK, 65, 0, 64), -1);
        assert_eq!(step(BLOCK * 65, bad, 65, 0, 64), -1);
        assert_eq!(step(BLOCK * 65, BLOCK, bad, 0, 64), -1);
        assert_eq!(step(BLOCK * 65, BLOCK, 65, bad, 64), -1);
        assert_eq!(step(BLOCK * 65, BLOCK, 65, 0, bad), -1);
    }
}

/// A positive result is a half-open hash query, low start and high end.
/// Reply codes 0/1/2 mean unknown, missing and confirmed respectively.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_resume_v1(
    count: i64,
    index: i64,
    remaining_ms: i64,
    flags: i64,
    reply: i64,
) -> i64 {
    use conest_core::providers::{RelayResume, relay_resume};
    let (Ok(count), Ok(index)) = (u32::try_from(count), u32::try_from(index)) else {
        return -1;
    };
    if !(0..=3).contains(&flags) || !(0..=2).contains(&reply) {
        return -1;
    }
    match relay_resume(
        count,
        index,
        remaining_ms,
        flags & 1 != 0,
        flags & 2 != 0,
        reply != 0,
        reply == 2,
    ) {
        RelayResume::Abort => -1,
        RelayResume::Put => 0,
        RelayResume::Reuse => -2,
        RelayResume::Query { start, end } => i64::from(start) | i64::from(end) << 32,
    }
}

#[test]
fn restored_ranges_are_bounded_and_fail_closed() {
    use conest_provider_resume_v1 as step;
    assert_eq!(step(69, 64, 1, 3, 0), 69 << 32 | 64);
    assert_eq!(step(69, 1, 1, 3, 0), 64 << 32);
    assert_eq!(step(69, 1, 1, 3, 2), -2);
    assert_eq!(step(69, 1, 0, 3, 2), 0);
    assert_eq!(step(i64::MAX, 1, 1, 3, 2), -1);
    assert_eq!(step(69, -1, 1, 3, 2), -1);
    assert_eq!(step(69, 1, 1, 7, 2), -1);
    assert_eq!(step(69, 1, 1, 3, 3), -1);
}

/// A positive delay is in milliseconds. Nonpositive results are commands.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_dispatch_v1(
    total: i64,
    served: i64,
    blocked: i64,
    idle_ms: i64,
    stall_ms: i64,
) -> i64 {
    if !(0..=1).contains(&blocked) {
        return 0;
    }
    conest_provider_dispatch_v2(total, served, -blocked, idle_ms, stall_ms)
}

/// available_ms = -1 requires an external change. A nonnegative value
/// bounds how soon the first eligible pinned server can accept work.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_dispatch_v2(
    total: i64,
    served: i64,
    available_ms: i64,
    idle_ms: i64,
    stall_ms: i64,
) -> i64 {
    use conest_core::providers::{RelayDispatch, relay_dispatch_after};
    if total < 0 || served < 0 || available_ms < -1 || idle_ms < 0 || stall_ms < 0 {
        return 0;
    }
    match relay_dispatch_after(
        total as u64,
        served as u64,
        available_ms == -1,
        idle_ms as u64,
        stall_ms as u64,
        available_ms.max(0) as u64,
    ) {
        RelayDispatch::Stop => 0,
        RelayDispatch::WaitForChange => -1,
        RelayDispatch::Initial => -2,
        RelayDispatch::Stalled => -3,
        RelayDispatch::Wait(delay) => delay as i64,
    }
}

/// Low 32 bits are the timeout in milliseconds, high 32 the piece count.
/// Zero refuses this offer. Only nonnegative values cross the domain boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_plan_v1(sealed_bytes: i64, remaining_ms: i64, slots: i64) -> i64 {
    if sealed_bytes <= 0 || remaining_ms <= 0 || slots <= 0 {
        return 0;
    }
    plan(sealed_bytes as u64, remaining_ms as u64, slots as u64)
        .map_or(0, |p| (i64::from(p.pieces) << 32) | i64::from(p.timeout_ms))
}

/// Milliseconds until another idempotent upload, or -1 to stop.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_retry_v1(submission: i64, attempts: i64, base_ms: i64) -> i64 {
    let submission = match submission {
        0 => Submission::ContentAddressed,
        1 => Submission::Uncertain,
        2 => Submission::Accepted,
        _ => return -1,
    };
    if attempts <= 0 || base_ms < 0 {
        return -1;
    }
    submission
        .retry_ms(attempts as u64, base_ms as u64)
        .map_or(-1, |ms| ms as i64)
}

/// Inspect or advance one submission claim. Bit order: exact descriptor,
/// stable object, provider acceptance, scoped request, matching scope.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_claim_v1(flags: i64, free: i64, event: i64) -> i64 {
    use conest_core::providers::{Claim, ClaimAction, ClaimEvent};
    if flags & !31 != 0 || free < 0 {
        return ClaimAction::Blocked as i64;
    }
    let event = match event {
        0 => ClaimEvent::Inspect,
        1 => ClaimEvent::Reserve,
        2 => ClaimEvent::Acknowledge,
        _ => return ClaimAction::Blocked as i64,
    };
    Claim {
        exact: flags & 1 != 0,
        related: flags & 2 != 0,
        accepted: flags & 4 != 0,
        scoped: flags & 8 != 0,
        owner_matches: flags & 16 != 0,
    }
    .decide(free as u64, event) as i64
}

#[cfg(test)]
mod claim_tests {
    use super::conest_provider_claim_v1 as decide;

    #[test]
    fn claim_commands_reject_bad_inputs_and_only_the_owner_can_acknowledge() {
        for args in [(-1, 1, 0), (32, 1, 0), (0, -1, 1), (0, 3, 3), (4, 3, 0)] {
            assert_eq!(decide(args.0, args.1, args.2), 0);
        }
        assert_eq!(decide(0, 3, 1), 5);
        assert_eq!(decide(3, 1, 2), 6);
        assert_eq!(decide(2, 4, 1), 4);
        assert_eq!(decide(7, 0, 0), 3);
        assert_eq!(decide(11, 1, 2), 4);
        assert_eq!(decide(27, 1, 2), 6);
        assert_eq!(decide(31, 0, 0), 3);
    }
}

#[cfg(test)]
mod tests {
    use super::{conest_provider_plan_v1 as plan, conest_provider_retry_v1 as retry};

    #[test]
    fn relay_dispatch_commands_and_delays_are_disjoint() {
        use super::conest_provider_dispatch_v1 as dispatch;
        use super::conest_provider_dispatch_v2 as after;
        assert_eq!(after(2, 0, -2, 0, 1), 0);
        assert_eq!(after(2, 0, -1, 0, 1), -1);
        assert_eq!(after(2, 0, 0, 0, 1), -2);
        assert_eq!(after(2, 0, 90, 0, 1), 90);
        assert_eq!(after(2, 1, 90, 1, 1), 90);
        assert_eq!(after(2, 2, 90, 1, 1), 0);
        assert_eq!(dispatch(2, 0, 0, 0, 1), -2);
        assert_eq!(dispatch(2, 1, 1, 5, 1), -1);
        assert_eq!(dispatch(2, 1, 0, 5, 1), -3);
        assert_eq!(dispatch(2, 1, 0, 0, i64::MAX), i64::MAX);
        assert_eq!(dispatch(2, 2, 0, 0, 1), 0);
        for (total, served, blocked, idle, stall) in [
            (-1, 0, 0, 0, 1),
            (2, -1, 0, 0, 1),
            (2, 0, 2, 0, 1),
            (2, 0, 0, -1, 1),
            (2, 0, 0, 0, -1),
        ] {
            assert_eq!(dispatch(total, served, blocked, idle, stall), 0);
        }
    }

    #[test]
    fn invalid_arguments_never_open_a_window_or_retry() {
        assert_eq!(plan(131088, 90000, 9), (8 << 32) | 60000);
        assert_eq!(plan(-1, 60000, 8), 0);
        assert_eq!(plan(1, -1, 8), 0);
        assert_eq!(plan(1, 1, -1), 0);
        assert_eq!(retry(0, 2, 300), 600);
        assert_eq!(retry(0, -1, 300), -1);
        assert_eq!(retry(0, 1, -1), -1);
        assert_eq!(retry(0, 4, i64::MAX), 600_000);
        for status in [-1, 1, 2, 3] {
            assert_eq!(retry(status, 1, 300), -1);
        }
    }
}
