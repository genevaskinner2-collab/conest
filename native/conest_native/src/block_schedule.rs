//! Value-only ABI for attachment source windows. No pointers, source
//! identities, object names, keys or file bytes cross this boundary.
use conest_core::block_schedule::{
    MAX_SOURCES, Source, Window, WindowLimits, choose, may_hedge, refill, refill_with_limits,
};

/// Positive results are late-route milliseconds. Zero preserves existing
/// evidence, -1 rests the route and -2 consumes its early probe.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_feedback_v1(sequence: i64, last_success: i64, flags: i64) -> i64 {
    use conest_core::block_schedule::{Feedback, feedback};
    if sequence <= 0 || last_success < 0 || !(0..=7).contains(&flags) {
        return -3;
    }
    match feedback(
        sequence as u64,
        last_success as u64,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
    ) {
        Feedback::Ignore => 0,
        Feedback::Late { millis } => i64::from(millis),
        Feedback::Rest => -1,
        Feedback::ProbeFailed => -2,
    }
}

#[test]
fn lease_feedback_distinguishes_deadlines_and_failed_probes() {
    let act = conest_block_feedback_v1;
    assert_eq!(act(1, 0, 3), 120_000);
    assert_eq!(act(2, 3, 3), 0);
    assert_eq!(act(2, 0, 6), 0);
    assert_eq!(act(2, 0, 1), -1);
    assert_eq!(act(2, 0, 5), -2);
    assert_eq!(act(2, 0, 8), -3);
    assert_eq!(act(0, 0, 1), -3);
    assert_eq!(act(1, -1, 3), -3);
}

struct Input {
    count: usize,
    capacity: u8,
    limit: u8,
    sources: [Source; MAX_SOURCES],
}

/// One byte per route (load, then measured/resting/late/provider flags),
/// then three nibbles (count, window, provider limit). Up to 21 preferred
/// source ordinals, each plus one, packed least significant first. A full
/// four-peer window may need a second refill. Zero is full, -1 invalid.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_schedule_v1(flags: u64, a: f64, b: f64, c: f64, d: f64) -> i64 {
    let Some(input) = decode(flags, [a, b, c, d]) else {
        return -1;
    };
    pack(refill(
        &input.sources[..input.count],
        input.capacity,
        input.limit,
    ))
}

/// Extend the v1 header with held (44..47), linked peers (48..51), the
/// active peer cap (52..54), retained providers (55..58) and their read
/// limit (59..62). The high bit is reserved. The result is a v1 window.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_schedule_v2(flags: u64, a: f64, b: f64, c: f64, d: f64) -> i64 {
    if flags >> 63 != 0 {
        return -1;
    }
    let Some(input) = decode(flags & ((1 << 44) - 1), [a, b, c, d]) else {
        return -1;
    };
    let limits = WindowLimits {
        held: ((flags >> 44) & 15) as u8,
        linked: ((flags >> 48) & 15) as u8,
        max_paths: ((flags >> 52) & 7) as u8,
        retained: ((flags >> 55) & 15) as u8,
        reads_per_account: ((flags >> 59) & 15) as u8,
    };
    pack(refill_with_limits(
        &input.sources[..input.count],
        input.capacity,
        input.limit,
        limits,
    ))
}

fn pack(window: Option<Window>) -> i64 {
    let Some(window) = window else {
        return -1;
    };
    let mut packed = 0;
    for (i, &source) in window.picks().iter().take(21).enumerate() {
        packed |= (source as i64 + 1) << (3 * i);
    }
    packed
}

/// The same four rows plus a mask of already assigned sources at bits
/// 44..47. Return a one-based ordinal, or zero when no route has room.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_choice_v1(flags: u64, a: f64, b: f64, c: f64, d: f64) -> i64 {
    let mask = ((flags >> 44) & 15) as u8;
    let Some(input) = decode(flags & !(15 << 44), [a, b, c, d]) else {
        return -1;
    };
    if mask >> input.count != 0 {
        return -1;
    }
    choose(
        &input.sources[..input.count],
        input.capacity,
        input.limit,
        mask,
    )
    .map_or(0, |index| index as i64 + 1)
}

/// Whether to reverse a pair of send routes. Low two flags indicate the
/// first route's measured/resting state, then two more for the second.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_route_v1(
    flags: i64,
    first_rate: f64,
    first_load: i64,
    second_rate: f64,
    second_load: i64,
) -> i64 {
    if flags & !15 != 0 {
        return -1;
    }
    conest_block_route_v2(flags, first_rate, first_load, second_rate, second_load)
}

/// Extends v1 with the first and second routes' late bits at 4 and 5.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_route_v2(
    flags: i64,
    first_rate: f64,
    first_load: i64,
    second_rate: f64,
    second_load: i64,
) -> i64 {
    let (Ok(first_load), Ok(second_load)) = (u8::try_from(first_load), u8::try_from(second_load))
    else {
        return -1;
    };
    if flags & !63 != 0 {
        return -1;
    }
    let source = |bits: i64, rate, load, late| Source {
        rate,
        load,
        measured: bits & 1 != 0,
        resting: bits & 2 != 0,
        late,
        ..Source::default()
    };
    conest_core::block_schedule::second_route_first(
        source(flags, first_rate, first_load, flags & 16 != 0),
        source(flags >> 2, second_rate, second_load, flags & 32 != 0),
    )
    .map_or(-1, i64::from)
}

/// -1 waits for the primary, 0 starts the hedge. Positive microseconds
/// request one delayed recheck while the primary can still complete.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_backup_v1(flags: i64, remaining_us: i64) -> i64 {
    use conest_core::block_schedule::{Backup, backup};
    if flags & !15 != 0 || remaining_us < 0 {
        return -1;
    }
    match backup(
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
        flags & 8 != 0,
        remaining_us as u64,
    ) {
        Backup::AwaitPrimary => -1,
        Backup::Hedge => 0,
        Backup::Recheck(us) => us as i64,
    }
}

#[test]
fn busy_backup_deadline_and_retirement() {
    use conest_block_backup_v1 as backup;
    assert_eq!(backup(1, 200), 0);
    assert_eq!(backup(3, 200), 200);
    assert_eq!(backup(5, 200), 200);
    assert_eq!(backup(13, 200), -1);
    assert_eq!(backup(13, 0), 0);
    assert_eq!(backup(16, 0), -1);
    assert_eq!(backup(1, -1), -1);
}

/// LAN usable, resting, late, then the transfer's probe was spent. Age
/// is microseconds since a proven delivery, or -1 for no recent clock.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_relay_v1(flags: i64, age_us: i64) -> i64 {
    if flags & !15 != 0 || age_us < -1 {
        return -1;
    }
    conest_core::block_schedule::relay_plan(
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
        flags & 8 != 0,
        u64::try_from(age_us).ok(),
    ) as i64
}

#[cfg(test)]
mod route_tests {
    use super::conest_block_relay_v1 as relay;
    use super::conest_block_route_v1 as swap;
    use super::conest_block_route_v2 as order;
    #[test]
    fn timely_route_wins_without_changing_the_v1_contract() {
        for flags in 0..16 {
            for load in [0, 1, 8, 255] {
                assert_eq!(
                    order(flags, 1.0, load, 3.0, 2),
                    swap(flags, 1.0, load, 3.0, 2)
                );
            }
        }
        assert_eq!(order(16, 8.0, 0, 1.0, 0), 1);
        assert_eq!(order(32, 1.0, 0, 8.0, 0), 0);
        assert_eq!(order(16 | 8, 1.0, 0, 8.0, 0), 0);
        assert_eq!(order(32 | 2, 8.0, 0, 1.0, 0), 1);
        assert_eq!(order(64, 1.0, 0, 8.0, 0), -1);
        assert_eq!(order(16, f64::NAN, 0, 8.0, 0), -1);
    }
    #[test]
    fn relay_decisions_preserve_fallback_and_reject_invalid_facts() {
        assert_eq!(relay(1, -1), 1);
        assert_eq!(relay(1, 180_000_000), 0);
        assert_eq!(relay(1, 180_000_001), 1);
        assert_eq!(relay(9, -1), 0);
        for flag in [0, 3, 5, 11, 13] {
            assert_eq!(relay(flag, 1), 2);
        }
        assert_eq!(relay(1, -2), -1);
        assert_eq!(relay(16, 1), -1);
    }
    #[test]
    fn outbound_route_order_rejects_bad_rates_loads_and_flags() {
        assert_eq!(swap(1, 1.0, 0, 3.0, 0), 0);
        assert_eq!(swap(1, 1.0, 1, 3.0, 0), 1);
        assert_eq!(swap(2, 1.0, 0, 0.1, 0), 1);
        assert_eq!(swap(8, 1.0, 0, 3.0, 0), 0);
        assert_eq!(swap(16, 1.0, 0, 3.0, 0), -1);
        assert_eq!(swap(0, 1.0, -1, 3.0, 0), -1);
        assert_eq!(swap(0, 1.0, 0, 3.0, 256), -1);
        assert_eq!(swap(0, 1.0, 0, f64::INFINITY, 0), -1);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_block_hedge_v1(
    sent: i64,
    hedged: i64,
    bytes: i64,
    in_flight: i64,
    limit: i64,
    share: f64,
    probe: i64,
) -> i64 {
    if sent < 0 || hedged < 0 || bytes < 1 || in_flight < 0 || limit < 1 || !matches!(probe, 0 | 1)
    {
        return 0;
    }
    i64::from(may_hedge(
        sent as u64,
        hedged as u64,
        bytes as u64,
        in_flight as u64,
        limit as u64,
        share,
        probe == 1,
    ))
}

fn decode(flags: u64, rates: [f64; MAX_SOURCES]) -> Option<Input> {
    let count = ((flags >> 32) & 15) as usize;
    let capacity = ((flags >> 36) & 15) as u8;
    let limit = ((flags >> 40) & 15) as u8;
    if flags >> 44 != 0 || !(1..=MAX_SOURCES).contains(&count) {
        return None;
    }
    let mut sources = [Source::default(); MAX_SOURCES];
    for (index, rate) in rates.into_iter().enumerate() {
        let row = (flags >> (8 * index)) as u8;
        if index >= count {
            if row != 0 || rate != 0.0 {
                return None;
            }
            continue;
        }
        sources[index] = Source {
            rate,
            load: row & 15,
            measured: row & 16 != 0,
            resting: row & 32 != 0,
            late: row & 64 != 0,
            provider: row & 128 != 0,
        };
    }
    Some(Input {
        count,
        capacity,
        limit,
        sources,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn constrained_windows_preserve_the_old_header_and_reject_wrong_masks() {
        let header = (2 << 32) | (2 << 36) | (2 << 40) | 0x8000;
        let plan = |limits| conest_block_schedule_v2(header | limits, 1.0, 1.0, 0.0, 0.0);
        assert_eq!(
            plan(0),
            conest_block_schedule_v1(header, 1.0, 1.0, 0.0, 0.0)
        );
        assert_eq!(plan(1 << 44), 2 | 2 << 3);
        assert_eq!(plan(2 << 55 | 1 << 59), 1 | 2 << 3 | 1 << 6);
        assert_eq!(plan(1 << 48 | 2 << 55 | 1 << 59), 2);
        assert_eq!(plan(1 << 48 | 1 << 52 | 2 << 55), 1 | 1 << 3);
        for invalid in [
            4 << 44,
            4 << 48,
            2 << 48,
            5 << 52,
            1 << 55,
            4 << 55,
            9 << 59,
            1 << 63,
        ] {
            assert_eq!(plan(invalid), -1);
        }
    }

    #[test]
    fn indexed_routes_and_hedge_limits() {
        let flags = (3 << 32) | (2 << 36) | (1 << 40) | 0x8081;
        let pick = |mask: u64| conest_block_choice_v1(flags | mask << 44, 9.0, 3.0, 1.0, 0.0);
        assert_eq!(pick(1), 3);
        assert_eq!(pick(5), 0);
        assert_eq!(pick(8), -1);
        assert_eq!(pick(16), -1);
        assert_eq!(conest_block_hedge_v1(90, 0, 10, 0, 2, 0.1, 0), 1);
        assert_eq!(conest_block_hedge_v1(0, 0, 10, 0, 2, 0.1, 1), 1);
        assert_eq!(conest_block_hedge_v1(0, 0, 10, 0, 2, 0.1, 2), 0);
        assert_eq!(conest_block_hedge_v1(0, -1, 10, 0, 2, 0.1, 1), 0);
    }

    #[test]
    fn boundaries_and_shared_provider_slots() {
        let header = (2 << 32) | (2 << 36) | (1 << 40);
        assert_eq!(
            conest_block_schedule_v1(header | 0x8080, 1.0, 1.0, 0.0, 0.0),
            1
        );
        assert_eq!(
            conest_block_schedule_v1(header | 0x8081, 1.0, 1.0, 0.0, 0.0),
            0
        );
        for invalid in [0, header | 1 << 44, header | 1 << 16, header | 0xf0f] {
            assert_eq!(conest_block_schedule_v1(invalid, 1.0, 1.0, 0.0, 0.0), -1);
        }
        let four = (4 << 32) | (8 << 36);
        let plan = conest_block_schedule_v1(four, 1.0, 1.0, 1.0, 1.0);
        for i in 0..21 {
            assert_eq!((plan >> (i * 3)) & 7, (i % 4) + 1);
        }
    }
}
