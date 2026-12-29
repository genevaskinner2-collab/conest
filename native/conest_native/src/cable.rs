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

// A fixed-width scratch buffer avoids move-only strings or shared handles.
// 80 bytes per row: kind, length, LE u16 port, LE i64 age, host bytes.
// On return the first eight rows contain length-prefixed socket addresses.
const HINT_ROW: usize = 80;

/// # Safety
/// Caller owns a writable buffer of max(count, 8) * 80 bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_cable_hints_v1(
    data: *mut u8,
    count: u32,
    port4: u16,
    port6: u16,
) -> i32 {
    if data.is_null() || count > 512 {
        return -1;
    }
    let count = count as usize;
    let bytes =
        unsafe { std::slice::from_raw_parts_mut(data, count.max(cable::DIAL_LIMIT) * HINT_ROW) };
    let mut hosts = Vec::with_capacity(count);
    for row in bytes.chunks_exact(HINT_ROW).take(count) {
        let len = row[1] as usize;
        if len == 0 || len > HINT_ROW - 12 || row[0] > 1 {
            return -1;
        }
        let Ok(host) = std::str::from_utf8(&row[12..12 + len]) else {
            return -1;
        };
        hosts.push(cable::DialHost {
            host,
            port: u16::from_le_bytes([row[2], row[3]]),
            age_us: (row[0] == 1).then(|| i64::from_le_bytes(row[4..12].try_into().unwrap())),
        });
    }
    let results = cable::dial_hints(&hosts, [port4, port6]);
    for (row, addr) in bytes.chunks_exact_mut(HINT_ROW).zip(&results) {
        let value = addr.to_string();
        if value.len() >= HINT_ROW {
            return -1;
        }
        row[0] = value.len() as u8;
        row[1..=value.len()].copy_from_slice(value.as_bytes());
    }
    results.len() as i32
}

#[cfg(test)]
#[test]
fn hints_stay_in_the_supplied_rows() {
    let mut rows = [0u8; 8 * HINT_ROW];
    rows[0] = 1;
    rows[1] = 9;
    rows[12..21].copy_from_slice(b"fe80::2%4");
    let n = unsafe { conest_cable_hints_v1(rows.as_mut_ptr(), 1, 0, 4000) };
    assert_eq!(n, 1);
    assert_eq!(&rows[1..=rows[0] as usize], b"[fe80::2%4]:4000");
    assert_eq!(
        unsafe { conest_cable_hints_v1(rows.as_mut_ptr(), 1, 0, 4000) },
        -1
    );
}
