//! Scalar-only own-device planning. No buffers or state retained.
use conest_core::sync_policy::{Decision, Resources, Scope, Speed};

fn code(decision: Decision) -> i32 {
    use Decision::*;
    match decision {
        Steady => 0,
        Fast => 1,
        Paused => 2,
        Cold => 3,
        LowBattery => 4,
        Saver => 5,
        UnconfirmedFast => 6,
        MeteredFast => 7,
        MeteredFile => 8,
    }
}

/// Three traffic decisions, each in a nibble. Bits 0..1 hold the speed.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_resources_v1(flags: u32) -> i32 {
    if flags >= 512 {
        return -1;
    }
    let speed = match flags & 3 {
        0 => Speed::Steady,
        1 => Speed::Fast,
        2 => Speed::Paused,
        _ => return -1,
    };
    let plan = Resources {
        speed,
        confirmed: flags & 4 != 0,
        cold: flags & 8 != 0,
        foreground: flags & 16 != 0,
        charging: flags & 32 != 0,
        metered: flags & 64 != 0,
        battery_low: flags & 128 != 0,
        saver: flags & 256 != 0,
    }
    .plan();
    code(plan.live) | code(plan.history) << 4 | code(plan.file) << 8
}

fn decode(input: i64) -> Option<Scope> {
    let bytes = input.to_le_bytes();
    if input >> 48 != 0
        || !bytes[..6]
            .iter()
            .all(|v| matches!(v, 0 | 7 | 30 | 90 | 255))
    {
        return None;
    }
    Some(Scope(std::array::from_fn(|i| bytes[i])))
}

/// Days per category, in increasing byte offsets. No implicit grant on errors.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_scope_v1(mine: i64, theirs: i64) -> i64 {
    let (Some(a), Some(b)) = (decode(mine), decode(theirs)) else {
        return -1;
    };
    let mut result = [0u8; 8];
    result[..6].copy_from_slice(&a.intersect(b).0);
    i64::from_le_bytes(result)
}

/// Relative queue in microseconds. A wait bound of -1 returns the most
/// recent reservation. -1 as a result refuses work without changing state.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_pace_v1(busy: i64, bytes: i64, rate: i64, max_wait: i64) -> i64 {
    use conest_core::sync_policy::Pace;
    if busy < 0 || bytes <= 0 || rate <= 0 || max_wait < -1 {
        return -1;
    }
    let step = if max_wait == -1 {
        Pace::Refund
    } else {
        Pace::Reserve {
            max_wait: max_wait as u64,
        }
    };
    step.remaining(busy as u64, bytes as u64, rate as u64)
        .map_or(-1, |remaining| remaining as i64)
}

/// Bits 0..1 select traffic, 2..3 are hold policies, 4..5 select resume,
/// 6 marks expiry and the remaining bits give the retry delay in seconds.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_queue_v1(kind: i64, age_us: i64, attempts: i64) -> i64 {
    use conest_core::sync_policy::{Event, Resume, Traffic};
    let event = match kind {
        0 => Event::Unknown,
        1 => Event::Control,
        2 => Event::HistoryRequest,
        3 => Event::HistoryPage,
        4 => Event::Digest,
        5 => Event::HistoryWait,
        6 => Event::FileInventory,
        7 => Event::FileQuery,
        8 => Event::GroupMessage,
        9 => Event::TelegramMessage,
        _ => return -1,
    };
    let Ok(attempts) = u64::try_from(attempts) else {
        return -1;
    };
    let plan = event.outbox(age_us, attempts);
    let traffic = match plan.traffic {
        Traffic::Live => 0,
        Traffic::History => 1,
        Traffic::File => 2,
    };
    let resume = match plan.resume {
        Resume::Keep => 0,
        Resume::Renew => 1,
        Resume::Discard => 2,
    };
    traffic
        | i64::from(plan.drop_paused) << 2
        | i64::from(plan.drop_unconfirmed) << 3
        | resume << 4
        | i64::from(plan.expired) << 6
        | i64::from(plan.retry_seconds) << 7
}

#[cfg(test)]
mod tests {
    use super::{conest_sync_resources_v1 as plan, conest_sync_scope_v1 as scope};
    #[test]
    fn queue_round_trips_delays_and_distinguishes_invalid_events() {
        use super::conest_sync_queue_v1 as queue;
        assert_eq!(queue(3, 0, 0), (5 << 7) | 13);
        assert_eq!(queue(5, 0, 31), (30 << 7) | 32);
        assert_eq!(queue(6, i64::MAX, i64::MAX), (1800 << 7) | 94);
        assert_eq!(queue(1, i64::MIN, 2), 15 << 7);
        assert_eq!(queue(1, 0, -1), -1);
        assert_eq!(queue(10, 0, 0), -1);
        assert_eq!(queue(-1, 0, 0), -1);
    }

    #[test]
    fn bounded_pacing_and_refund_codes() {
        use super::conest_sync_pace_v1 as step;
        assert_eq!(step(7, 1, 262_144, 7), 11);
        assert_eq!(step(11, 1, 262_144, 7), -1);
        assert_eq!(step(11, 1, 262_144, -1), 7);
        assert_eq!(step(1, 1, 262_144, -1), 0);
        assert_eq!(step(1, 1, 262_144, -2), -1);
        assert_eq!(step(-1, 1, 1, 1), -1);
        assert_eq!(step(0, -1, 1, 1), -1);
        assert_eq!(step(0, 1, -1, 1), -1);
        assert_eq!(step(0, i64::MAX, 1, 0), -1);
    }

    #[test]
    fn stable_decision_codes_and_invalid_inputs() {
        assert_eq!(plan(0), 0);
        assert_eq!(plan(1), 0x661);
        assert_eq!(plan(2), 0x222);
        assert_eq!(plan(5), 0x111);
        assert_eq!(plan(69), 0x871);
        assert_eq!(plan(8), 0x330);
        assert_eq!(plan(128), 0x440);
        assert_eq!(plan(256), 0x550);
        for invalid in [3, 511, 512, u32::MAX] {
            assert_eq!(plan(invalid), -1);
        }
        let a = 0xff00_ff07_001e;
        let b = 0x00ff_ffff_5a07;
        assert_eq!(scope(a, b), 0x0000_ff07_0007);
        for invalid in [-1, 1, 0xfe00, 1 << 48] {
            assert_eq!(scope(a, invalid), -1);
            assert_eq!(scope(invalid, a), -1);
        }
    }
}
