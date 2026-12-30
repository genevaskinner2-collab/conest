//! One immutable event in, four network plans out. No strings, identifiers,
//! allocations or persistent handles cross this boundary.
use conest_core::adaptation::{Budget, Cost, Fanout, Mode, Plan, Power, Resources, Setting};

fn boolean(value: u32) -> Option<Option<bool>> {
    match value {
        0 => Some(None),
        1 => Some(Some(false)),
        2 => Some(Some(true)),
        _ => None,
    }
}

fn resources(bits: u32) -> Option<Resources> {
    let setting = match bits & 7 {
        0 => Setting::Balanced,
        1 => Setting::Eco,
        2 => Setting::Fast,
        3 => Setting::Cold,
        4 => Setting::Automatic,
        _ => return None,
    };
    let fixed = match (bits >> 3) & 3 {
        0 => None,
        1 => Some(Mode::Unconstrained),
        2 => Some(Mode::Limited),
        _ => Some(Mode::Saver),
    };
    let percent = match bits >> 11 {
        0 => None,
        n @ 1..=101 => Some((n - 1) as u8),
        _ => return None,
    };
    Some(Resources {
        setting,
        fixed,
        phone: bits & 32 != 0,
        power: Power {
            has_battery: boolean((bits >> 6) & 3)?,
            charging: boolean((bits >> 8) & 3)?,
            saver: bits & 1024 != 0,
            percent,
        },
    })
}

fn encode(plan: Plan) -> i64 {
    let mode = match plan.mode {
        Mode::Unconstrained => 0,
        Mode::Limited => 1,
        Mode::Saver => 2,
    };
    let budget = match plan.budget {
        Budget::Full => 0,
        Budget::Reduced => 1,
        Budget::Eco => 2,
        Budget::Cold => 3,
        Budget::Saver => 4,
    };
    let fanout = match plan.fanout {
        Fanout::Single => 0,
        Fanout::Escalating => 1,
        Fanout::All => 2,
    };
    mode | (budget << 2)
        | (fanout << 5)
        | (i64::from(plan.quiet_foreground) << 7)
        | (i64::from(plan.quiet_background) << 8)
        | (i64::from(plan.periodic) << 9)
}

/// Two low bits for the resolved setting, then ten per network class.
#[unsafe(no_mangle)]
pub extern "C" fn conest_energy_plan_v1(bits: u32) -> i64 {
    let Some(input) = resources(bits) else {
        return -1;
    };
    let mut result = match input.effective() {
        Setting::Balanced => 0,
        Setting::Eco => 1,
        Setting::Fast => 2,
        Setting::Cold => 3,
        Setting::Automatic => return -1,
    };
    for (i, cost) in [Cost::Unmetered, Cost::Metered, Cost::Roaming, Cost::Offline]
        .into_iter()
        .enumerate()
    {
        result |= encode(input.plan(cost)) << (2 + 10 * i);
    }
    result
}

/// Append-only ContentClass ordinal and six masks in TransportKind order.
/// Only the local registry supplies capabilities. Return -1 on invalid input.
#[unsafe(no_mangle)]
pub extern "C" fn conest_content_routes_v1(
    content: u32,
    all: u32,
    bulk: u32,
    direct: u32,
    device: u32,
    contact: u32,
    peer: u32,
) -> i64 {
    use conest_core::adaptation::{ContentRoutes, Payload};
    let payload = match content {
        1 | 2 => Payload::Control,
        0 | 3 | 4 | 8 => Payload::Ordinary,
        5 | 6 => Payload::File,
        7 => Payload::LargeFile,
        _ => return -1,
    };
    ContentRoutes { all, bulk, direct }
        .allowed(payload, device, contact, peer)
        .map_or(-1, i64::from)
}

#[cfg(test)]
mod route_tests {
    use super::conest_content_routes_v1 as routes;
    #[test]
    fn content_wire_order_and_invalid_masks() {
        let expected = [10, 15, 15, 10, 10, 2, 2, 2, 10];
        for (index, value) in expected.into_iter().enumerate() {
            assert_eq!(routes(index as u32, 15, 7, 3, 1, 4, 0), value);
        }
        assert_eq!(routes(7, 15, 7, 3, 0, 0, 0), 3);
        assert_eq!(routes(9, 15, 7, 3, 0, 0, 0), -1);
        assert_eq!(routes(0, 15, 7, 8, 0, 0, 0), -1);
        assert_eq!(routes(0, 15, 16, 0, 0, 0, 0), -1);
        assert_eq!(routes(1, 15, 7, 3, 0, 0, 16), -1);
    }
}

#[cfg(test)]
mod tests {
    use super::conest_energy_plan_v1 as plan;

    #[test]
    fn wire_values_and_invalid_readings() {
        assert_eq!(
            plan(0),
            (0x25 << 32) | (0x1a5 << 22) | (0xa5 << 12) | (0x1a5 << 2)
        );
        assert_eq!(plan(4 | 32) & 3, 3);
        assert_eq!(plan(4 | 32 | 8) & 3, 0);
        assert_eq!((plan(1024) >> 2) & 1023, 0x12);
        assert_eq!((plan(2) >> 2) & 1023, 0x3c0);
        for invalid in [5, 6, 7, 3 << 6, 3 << 8, 102 << 11, u32::MAX] {
            assert_eq!(plan(invalid), -1);
        }
    }
}

/// Two bits per route. Gate bits are device LAN, contact LAN, device
/// online and contact online. The upper two result bits stay clear.
#[unsafe(no_mangle)]
pub extern "C" fn conest_transport_plan_v1(
    count: u32,
    eligible: u32,
    online: u32,
    lan: u32,
    device: u64,
    contact: u64,
    gates: u32,
) -> i64 {
    if gates > 15 {
        return -1;
    }
    conest_core::adaptation::TransportPlan {
        count,
        eligible,
        online,
        lan,
        device,
        contact,
    }
    .resolve(gates & 3 == 3, gates & 12 == 12)
    .map_or(-1, |bits| bits as i64)
}

/// i64::MIN denotes no work. All other times are signed epoch microseconds.
#[unsafe(no_mangle)]
pub extern "C" fn conest_cold_deadline_v1(
    check: i64,
    retry: i64,
    last_wake: i64,
    spacing: i64,
    round: u32,
) -> i64 {
    conest_core::adaptation::next_cold_wake(
        (check != i64::MIN).then_some(check),
        (retry != i64::MIN).then_some(retry),
        last_wake,
        spacing,
        round,
    )
    .unwrap_or(i64::MIN)
}

/// The low two bits encode idle, always on, off, or exempt.
/// Next bits are running, held by a send or refresh, and in use.
#[unsafe(no_mangle)]
pub extern "C" fn conest_cold_route_v1(bits: u32, age: i64, cap: i64, step: i64) -> i64 {
    use conest_core::adaptation::{ColdAction, ColdPolicy};
    if bits > 31 || age < 0 || cap < 0 || step < 0 {
        return i64::MIN;
    }
    let policy = match bits & 3 {
        0 => ColdPolicy::Idle,
        1 => ColdPolicy::AlwaysOn,
        2 => ColdPolicy::Off,
        _ => ColdPolicy::Exempt,
    };
    match policy.reconcile(bits & 4 != 0, bits & 8 != 0, bits & 16 != 0, age, cap, step) {
        ColdAction::Keep => 0,
        ColdAction::Start => -1,
        ColdAction::Stop => -2,
        ColdAction::Recheck(delay) => delay,
    }
}

/// Milliseconds, heartbeat in the high word and optional poll in the low word.
#[unsafe(no_mangle)]
pub extern "C" fn conest_poll_cadence_v1(bits: u32, factor: u32) -> i64 {
    use conest_core::adaptation::{PollState, PollTraffic};
    if bits > 255 || !(1..=8).contains(&factor) {
        return -1;
    }
    let traffic = match bits >> 6 {
        0 => PollTraffic::Quiet,
        1 => PollTraffic::Pushed,
        2 => PollTraffic::Relayed,
        _ => return -1,
    };
    let (poll, heartbeat) = PollState {
        foreground: bits & 1 != 0,
        busy: bits & 2 != 0,
        android: bits & 4 != 0,
        background_allowed: bits & 8 != 0,
        cold: bits & 16 != 0,
        receipt_due: bits & 32 != 0,
        factor,
        traffic,
    }
    .cadence();
    (i64::from(heartbeat) << 32) | i64::from(poll.unwrap_or(0))
}

/// -2 asks for the deadline, -1 records a timeout, nonnegative samples
/// update the per-route estimate. A zero estimate means no reply yet.
#[unsafe(no_mangle)]
pub extern "C" fn conest_relay_timing_v1(previous: i64, sample: i64) -> i64 {
    use conest_core::adaptation::{fetch_timeout, relay_estimate};
    if previous < 0 || sample < -2 {
        return -1;
    }
    let value = match sample {
        -2 => fetch_timeout(previous as u64),
        -1 => relay_estimate(previous as u64, None),
        n => relay_estimate(previous as u64, Some(n as u64)),
    };
    value.min(i64::MAX as u64) as i64
}

/// Low byte is the next streak, high byte is the delay in seconds.
/// Only an empty fetch supplies an elapsed duration.
#[unsafe(no_mangle)]
pub extern "C" fn conest_relay_retry_v1(event: u32, previous: u32, elapsed_us: i64) -> i32 {
    use conest_core::adaptation::{RelayFeedback, relay_retry};
    if previous > 6 || elapsed_us < 0 || (event != 0 && elapsed_us != 0) {
        return -1;
    }
    let response = match event {
        0 => RelayFeedback::Empty {
            elapsed_us: elapsed_us as u64,
        },
        1 => RelayFeedback::SlowConsumer,
        2 => RelayFeedback::OutstandingLease,
        3 => RelayFeedback::Acknowledged,
        _ => return -1,
    };
    let (streak, delay) = relay_retry(previous as u8, response);
    i32::from(streak) | (i32::from(delay) << 8)
}

#[cfg(test)]
mod retry_tests {
    use super::conest_relay_retry_v1 as retry;

    #[test]
    fn retry_wire_values_and_invalid_samples() {
        assert_eq!(retry(0, 0, 0), 0x101);
        assert_eq!(retry(0, 5, 1_000_000), 0);
        assert_eq!(retry(1, 6, 0), 0x3c06);
        assert_eq!(retry(2, 4, 0), 4);
        assert_eq!(retry(3, 4, 0), 0);
        for (event, count, elapsed) in [(0, 0, -1), (0, 7, 0), (1, 2, 1), (4, 0, 0)] {
            assert_eq!(retry(event, count, elapsed), -1);
        }
    }
}

/// # Safety
/// Caller supplies count readable, aligned pairs of i64 for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_relay_watch_v1(
    routes: *const [i64; 2],
    count: usize,
    slot: u8,
) -> i64 {
    if count > 256 || routes.is_null() || !routes.is_aligned() {
        return i64::MIN;
    }
    let rows = unsafe { std::slice::from_raw_parts(routes, count) };
    conest_core::adaptation::relay_watch(rows, slot.into()).unwrap_or(i64::MIN)
}
