use conest_core::cable::{self, Endpoint, Probe};

#[unsafe(no_mangle)]
pub extern "C" fn conest_cable_change_v1(flags: u32) -> i32 {
    if flags > 1023 {
        return -1;
    }
    let change = cable::link_change(cable::LinkObservation {
        prior: flags & 1 != 0,
        old_pingable: flags & 2 != 0,
        pingable: flags & 4 != 0,
        ipv4: flags & 8 != 0,
        ipv6: flags & 16 != 0,
        enable_ipv6: flags & 32 != 0,
        same_adapter: flags & 64 != 0,
        same_v4: flags & 128 != 0,
        same_v6: flags & 256 != 0,
        initial: flags & 512 != 0,
    });
    i32::from(change.include)
        | i32::from(change.retain) << 1
        | i32::from(change.arrived) << 2
        | i32::from(change.departed) << 3
}

#[test]
fn address_changes_only_matter_on_enabled_families() {
    let change = conest_cable_change_v1;
    assert_eq!(change(12), 5);
    assert_eq!(change(524), 1);
    assert_eq!(change(31 + 64 + 128), 3);
    assert_eq!(change(31 + 64 + 128 + 32), 13);
    assert_eq!(change(3), 8);
    assert_eq!(change(1024), -1);
}

fn file_candidate(flags: i32) -> cable::FileCandidate {
    cable::FileCandidate {
        listed: flags & 1 != 0,
        has_port: flags & 2 != 0,
        group: flags & 4 != 0,
        ipv4: flags & 8 != 0,
        binary: flags & 16 != 0,
        cooling: flags & 32 != 0,
    }
}

/// Age of the best proven candidate so far, or -1 before the first choice.
#[unsafe(no_mangle)]
pub extern "C" fn conest_cable_file_v1(age: i64, best: i64, flags: i32) -> i32 {
    if best < -1 || !(0..=127).contains(&flags) {
        return -1;
    }
    let candidate = file_candidate(flags);
    let plan = cable::file_plan(candidate, age, (best >= 0).then_some(best), flags & 64 != 0);
    i32::from(plan.select) | i32::from(plan.renew) << 1
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_cable_contact_file_v1(age: i64, best: i64, flags: i32) -> i32 {
    if best < -1 || !(0..=127).contains(&flags) {
        return -1;
    }
    i32::from(cable::contact_file_plan(
        file_candidate(flags),
        age,
        (best >= 0).then_some(best),
        flags & 64 != 0,
    ))
}

#[test]
fn contact_file_mask_excludes_group_authority() {
    use conest_cable_contact_file_v1 as file;
    assert_eq!(file(0, -1, 11), 1);
    assert_eq!(file(0, -1, 75), 0);
    assert_eq!(file(0, -1, 91), 1);
    assert_eq!(file(0, -1, 95), 0);
    assert_eq!(file(0, -1, 123), 0);
    assert_eq!(file(0, -2, 91), -1);
    assert_eq!(file(0, -1, 128), -1);
}

#[test]
fn cable_file_flags_and_ages() {
    assert_eq!(conest_cable_file_v1(0, -1, 3), 1);
    assert_eq!(conest_cable_file_v1(0, -1, 67), 0);
    assert_eq!(conest_cable_file_v1(540_000_000, -1, 95), 3);
    assert_eq!(conest_cable_file_v1(540_000_000, -1, 127), 2);
    assert_eq!(conest_cable_file_v1(0, -2, 95), -1);
    assert_eq!(conest_cable_file_v1(0, -1, 128), -1);
}

/// Relative ages in microseconds. The caller retains the interface,
/// endpoint and group capability and checks their current ownership.
#[unsafe(no_mangle)]
pub extern "C" fn conest_cable_proof_v1(proof: i64, seen: i64, group: i32) -> i32 {
    if !matches!(group, 0 | 1) {
        return -1;
    }
    let uses = cable::proof_use(proof, seen, group == 1);
    i32::from(uses.route)
        | i32::from(uses.file) << 1
        | i32::from(uses.host) << 2
        | i32::from(uses.port) << 3
        | i32::from(uses.renew) << 4
}

#[test]
fn cable_proof_mask_distinguishes_group_and_contact() {
    assert_eq!(conest_cable_proof_v1(0, 0, 1), 15);
    assert_eq!(conest_cable_proof_v1(540_000_000, 0, 1), 31);
    assert_eq!(conest_cable_proof_v1(600_000_001, 0, 1), 16);
    assert_eq!(conest_cable_proof_v1(600_000_001, 0, 0), 29);
    assert_eq!(conest_cable_proof_v1(0, 0, 2), -1);
}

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
pub extern "C" fn conest_cable_recovery_v1(failures: i64, state: i32) -> i32 {
    use cable::{DirectCheck, DirectRecovery};
    let Ok(failures) = u32::try_from(failures) else {
        return -1;
    };
    let check = match state {
        0 => DirectCheck::Idle,
        1 => DirectCheck::Pending,
        2 => DirectCheck::Cooling,
        3 => DirectCheck::Offline,
        4 => DirectCheck::Reachable,
        5 => DirectCheck::Unreachable,
        _ => return -1,
    };
    match cable::direct_recovery(failures, check) {
        DirectRecovery::Keep => 0,
        DirectRecovery::Probe => 1,
        DirectRecovery::Switch => 2,
        DirectRecovery::Demote => 3,
    }
}

#[test]
fn recovery_rejects_truncation_and_unknown_probe_states() {
    let recover = conest_cable_recovery_v1;
    assert_eq!(recover(2, 0), 1);
    assert_eq!(recover(3, 4), 0);
    assert_eq!(recover(4, 4), 2);
    assert_eq!(recover(4, 3), 3);
    assert_eq!(recover(4, 6), -1);
    assert_eq!(recover(-1, 0), -1);
    assert_eq!(recover(1 << 32, 0), -1);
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

/// # Safety
/// Caller owns a writable array of 3 * count consecutive i64s for the
/// duration of the call. Each row is [interface, age_us, identity flags].
/// Return -1 on invalid input, 0 to refuse, 1 to insert or 2 + refresh slot.
/// On acceptance the first two words are the low and high eviction masks.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_cable_admit_v1(
    data: *mut i64,
    count: u32,
    interface: i64,
    proved: u32,
    links: u32,
    capacity: u32,
) -> i32 {
    if data.is_null()
        || !data.is_aligned()
        || proved > 1
        || links == 0
        || capacity == 0
        || links > 16
        || capacity > 8
        || count > links * capacity
    {
        return -1;
    }
    let count = count as usize;
    let buf = unsafe { std::slice::from_raw_parts_mut(data, count * 3) };
    let mut leases = [cable::Lease::default(); cable::MAX_LEASES];
    for (row, slot) in buf.chunks_exact(3).zip(leases.iter_mut()) {
        let flags = row[2];
        if !(0..=15).contains(&flags) {
            return -1;
        }
        *slot = cable::Lease {
            interface: row[0],
            age_us: row[1],
            same_device: flags & 1 != 0,
            same_address: flags & 2 != 0,
            same_adapter: flags & 4 != 0,
            proved: flags & 8 != 0,
        };
    }
    let Some(plan) = cable::admit(
        &leases[..count],
        interface,
        proved == 1,
        links as usize,
        capacity as usize,
    ) else {
        return 0;
    };
    if count > 0 {
        buf[0] = plan.remove as i64;
        buf[1] = (plan.remove >> 64) as i64;
    }
    plan.refresh.map_or(1, |index| 2 + index as i32)
}
