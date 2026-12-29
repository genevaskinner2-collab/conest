use conest_core::delivery_routes::{LIMIT, Observation, preferred};

/// # Safety
/// Caller provides count aligned observations and a separate writable buffer
/// of count u16 indices, valid only for this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_delivery_routes_v1(
    rows: *const Observation,
    count: usize,
    now_us: i64,
    online: u8,
    out: *mut u16,
) -> i32 {
    if count > LIMIT
        || online > 1
        || rows.is_null()
        || out.is_null()
        || !rows.is_aligned()
        || !out.is_aligned()
    {
        return -1;
    }
    let input = unsafe { std::slice::from_raw_parts(rows, count) };
    let output = unsafe { std::slice::from_raw_parts_mut(out, count) };
    preferred(input, now_us, online == 1, output).map_or(-1, |n| n as i32)
}

/// # Safety
/// Caller provides count aligned flags and latency pairs, and a disjoint
/// array with space for count u16 indices. No pointers are retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_transport_order_v1(
    rows: *const conest_core::delivery_routes::Candidate,
    count: usize,
    options: u8,
    out: *mut u16,
) -> i32 {
    if count > LIMIT
        || options > 3
        || rows.is_null()
        || out.is_null()
        || !rows.is_aligned()
        || !out.is_aligned()
    {
        return -1;
    }
    let input = unsafe { std::slice::from_raw_parts(rows, count) };
    let output = unsafe { std::slice::from_raw_parts_mut(out, count) };
    conest_core::delivery_routes::transports(input, options & 1 != 0, options & 2 != 0, output)
        .map_or(-1, |n| n as i32)
}

#[repr(C)]
pub struct PathFeedback {
    rtt_ms: f64,
    bytes_per_second: f64,
    loss: f64,
    samples: i64,
    streak: i64,
}

/// Update one snapshot in place. Negative one represents an absent sample.
/// # Safety
/// Caller provides an aligned writable snapshot for this call alone.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_path_feedback_v1(
    state: *mut PathFeedback,
    event: u8,
    rtt_us: i64,
    bytes: i64,
    took_us: i64,
) -> i32 {
    use conest_core::delivery_routes::{Backoff, Feedback};
    if state.is_null() || !state.is_aligned() {
        return -1;
    }
    let raw = unsafe { &mut *state };
    let valid = |x: f64| x == -1. || (x.is_finite() && x >= 0.);
    if !(0.0..=1.0).contains(&raw.loss)
        || !(0..=64).contains(&raw.streak)
        || raw.samples < 0
        || !valid(raw.rtt_ms)
        || !valid(raw.bytes_per_second)
        || (raw.samples == 0) != (raw.bytes_per_second == -1.)
    {
        return -1;
    }
    let mut path = Feedback {
        rtt_ms: (raw.rtt_ms != -1.).then_some(raw.rtt_ms),
        throughput: (raw.samples != 0).then_some(raw.bytes_per_second),
        loss: raw.loss,
        streak: raw.streak as u8,
        samples: raw.samples as u64,
    };
    let seconds = match event {
        0 => {
            path.success(
                u64::try_from(rtt_us).ok(),
                bytes.max(0) as u64,
                took_us.max(0) as u64,
            );
            0
        }
        1 => path.failure(Backoff::Transport, true),
        2 => path.failure(Backoff::Local, true),
        3 => path.failure(Backoff::Internet, true),
        4 => path.failure(Backoff::Transport, false),
        _ => return -1,
    };
    *raw = PathFeedback {
        rtt_ms: path.rtt_ms.unwrap_or(-1.),
        bytes_per_second: path.throughput.unwrap_or(-1.),
        loss: path.loss,
        samples: path.samples.min(i64::MAX as u64) as i64,
        streak: path.streak as i64,
    };
    seconds as i32
}

/// # Safety
/// Caller provides count aligned score pairs and a disjoint array
/// for count u16 indices. No pointers are retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_relay_preference_v1(
    rows: *const conest_core::delivery_routes::RelayScore,
    count: usize,
    out: *mut u16,
) -> i32 {
    if count > LIMIT || rows.is_null() || out.is_null() || !rows.is_aligned() || !out.is_aligned() {
        return -1;
    }
    let input = unsafe { std::slice::from_raw_parts(rows, count) };
    let output = unsafe { std::slice::from_raw_parts_mut(out, count) };
    if conest_core::delivery_routes::relay_preference(input, output) {
        count as i32
    } else {
        -1
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_relay_refusal_v1(previous_seconds: u32, overlapping: u8) -> u32 {
    conest_core::delivery_routes::relay_refusal(previous_seconds, overlapping != 0)
}

/// # Safety
/// Caller provides count aligned observations and a disjoint count-item
/// result buffer, each valid for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_probe_order_v1(
    rows: *const conest_core::delivery_routes::Probe,
    count: usize,
    invite: u8,
    out: *mut u16,
) -> i32 {
    if count > LIMIT
        || invite > 1
        || rows.is_null()
        || out.is_null()
        || !rows.is_aligned()
        || !out.is_aligned()
    {
        return -1;
    }
    let rows = unsafe { std::slice::from_raw_parts(rows, count) };
    let out = unsafe { std::slice::from_raw_parts_mut(out, count) };
    conest_core::delivery_routes::rank_probes(rows, invite != 0, out).map_or(-1, |n| n as i32)
}

/// # Safety
/// Caller provides count aligned observations and a disjoint buffer for
/// count - sources u16 indices. Neither pointer escapes the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_relay_aliases_v1(
    rows: *const conest_core::delivery_routes::RelayAlias,
    count: usize,
    sources: usize,
    out: *mut u16,
) -> i32 {
    if count > LIMIT
        || sources > count
        || rows.is_null()
        || out.is_null()
        || !rows.is_aligned()
        || !out.is_aligned()
    {
        return -1;
    }
    let input = unsafe { std::slice::from_raw_parts(rows, count) };
    let output = unsafe { std::slice::from_raw_parts_mut(out, count - sources) };
    conest_core::delivery_routes::relay_aliases(input, sources, output).map_or(-1, |n| n as i32)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_delivery_pass_v1(options: u32) -> u64 {
    conest_core::delivery_routes::delivery_pass(options).unwrap_or(u64::MAX)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_adapter_pass_v1(
    auto: u32,
    preferred: u32,
    live: u32,
    allowed: u32,
    flags: u32,
) -> u32 {
    conest_core::delivery_routes::adapter_pass(auto, preferred, live, allowed, flags)
        .unwrap_or(u32::MAX)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_delivery_paths_v1(flags: u32) -> u32 {
    // Invalid settings cannot authorize a connection.
    conest_core::delivery_routes::delivery_paths(flags).unwrap_or(0)
}
