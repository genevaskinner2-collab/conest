use conest_core::cable::{self, Endpoint, Probe};

#[unsafe(no_mangle)]
pub extern "C" fn conest_cable_probe_v1(age: i64, active: i32, queued: i32, waiting: i32) -> i32 {
    if active < 0 || queued < 0 || !(0..=1).contains(&waiting) {
        return -1;
    }
    match cable::probe(
        (age >= 0).then_some(age),
        active as u32,
        queued as u32,
        waiting != 0,
    ) {
        Probe::Wait => 0,
        Probe::Send => 1,
        Probe::Queue => 2,
        Probe::Reject => 3,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_cable_endpoint_v1(flags: u32) -> i32 {
    if flags > 31 {
        return -1;
    }
    match cable::endpoint(
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
        flags & 8 != 0,
        flags & 16 != 0,
    ) {
        Endpoint::Keep => 0,
        Endpoint::Renew => 1,
        Endpoint::Install => 2,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_cable_outcome_v1(failures: i32, success: i32, since_ping: i64) -> i32 {
    if !(0..=2).contains(&failures) || !(0..=1).contains(&success) {
        return -1;
    }
    cable::outcome(
        failures as u8,
        success != 0,
        (since_ping >= 0).then_some(since_ping),
    ) as i32
}
