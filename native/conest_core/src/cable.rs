//! Offline link admission. Socket handles and authenticated proof identities
//! stay with the host. A beacon alone never authorizes a file endpoint.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Probe {
    Wait,
    Send,
    Queue,
    Reject,
}

pub const MAX_IN_FLIGHT: u32 = 4;
pub const MAX_WAITING: u32 = 8;
const RETRY_US: i64 = 30_000_000;

/// One local interface index across two OS listings. Socket ownership,
/// addresses and device proofs never leave the host.
#[derive(Clone, Copy, Default)]
pub struct LinkObservation {
    pub prior: bool,
    pub old_pingable: bool,
    pub pingable: bool,
    pub ipv4: bool,
    pub ipv6: bool,
    pub enable_ipv6: bool,
    pub same_adapter: bool,
    pub same_v4: bool,
    pub same_v6: bool,
    pub initial: bool,
}

#[derive(Debug, Eq, PartialEq)]
pub struct LinkChange {
    pub include: bool,
    pub retain: bool,
    pub arrived: bool,
    pub departed: bool,
}

/// A reused interface number cannot inherit a proof. Address churn in
/// a disabled family cannot invalidate an otherwise identical adapter.
pub fn link_change(link: LinkObservation) -> LinkChange {
    let include = link.ipv4 || link.enable_ipv6 && link.ipv6;
    let retain = include
        && link.prior
        && link.same_adapter
        && link.same_v4
        && (!link.enable_ipv6 || link.same_v6);
    LinkChange {
        include,
        retain,
        arrived: include && !retain && link.pingable && !link.initial,
        departed: link.prior && !retain && link.old_pingable,
    }
}

pub fn probe(age_us: Option<i64>, active: u32, queued: u32, waiting: bool) -> Probe {
    if age_us.is_some_and(|age| (0..RETRY_US).contains(&age)) {
        return Probe::Wait;
    }
    if active < MAX_IN_FLIGHT {
        Probe::Send
    } else if waiting || queued >= MAX_WAITING {
        Probe::Reject
    } else {
        Probe::Queue
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Endpoint {
    Keep,
    Renew,
    Install,
}

/// The direct port must originate from a fresh authenticated contact.
/// Preserve a reachable LAN path except for a changed proof of that host.
pub fn endpoint(
    direct: bool,
    same_host: bool,
    same_protocol: bool,
    usable: bool,
    local_lan: bool,
) -> Endpoint {
    if !direct {
        return Endpoint::Keep;
    }
    if same_host && same_protocol && usable {
        return Endpoint::Renew;
    }
    if usable && local_lan && !same_host {
        Endpoint::Keep
    } else {
        Endpoint::Install
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DirectCheck {
    Idle,
    Pending,
    Cooling,
    Offline,
    Reachable,
    Unreachable,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DirectRecovery {
    Keep,
    Probe,
    Switch,
    Demote,
}

/// Count every failed PUT, including concurrent failures observed while
/// one TCP check was pending. A listening port does not prove the peer
/// is accepting file blocks.
pub fn direct_recovery(failures: u32, check: DirectCheck) -> DirectRecovery {
    if failures < 2 {
        return DirectRecovery::Keep;
    }
    match check {
        DirectCheck::Pending | DirectCheck::Cooling => DirectRecovery::Keep,
        DirectCheck::Offline => DirectRecovery::Demote,
        DirectCheck::Idle => DirectRecovery::Probe,
        DirectCheck::Reachable if failures < 4 => DirectRecovery::Keep,
        DirectCheck::Reachable | DirectCheck::Unreachable => DirectRecovery::Switch,
    }
}

#[test]
fn joined_failures_still_count_when_the_probe_returns() {
    use DirectCheck::*;
    use DirectRecovery::*;
    for n in 0..=8 {
        assert_eq!(direct_recovery(n, Pending), Keep);
        assert_eq!(direct_recovery(n, Cooling), Keep);
        assert_eq!(direct_recovery(n, Idle), if n < 2 { Keep } else { Probe });
        assert_eq!(
            direct_recovery(n, Offline),
            if n < 2 { Keep } else { Demote }
        );
        assert_eq!(
            direct_recovery(n, Reachable),
            if n < 4 { Keep } else { Switch }
        );
        assert_eq!(
            direct_recovery(n, Unreachable),
            if n < 2 { Keep } else { Switch }
        );
    }
}

/// Only a consecutive run retires a proved address. The last failure
/// requests discovery on that interface, respecting the shared cooldown.
pub fn outcome(failures: u8, success: bool, since_ping_us: Option<i64>) -> u8 {
    if success {
        0
    } else if failures < 2 {
        failures + 1
    } else if since_ping_us.is_some_and(|age| (0..RETRY_US).contains(&age)) {
        3
    } else {
        4
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_a_change_to_the_live_link_can_retire_a_proof() {
        let link = LinkObservation {
            prior: true,
            old_pingable: true,
            pingable: true,
            ipv4: true,
            ipv6: true,
            same_adapter: true,
            same_v4: true,
            ..Default::default()
        };
        assert_eq!(
            link_change(link),
            LinkChange {
                include: true,
                retain: true,
                arrived: false,
                departed: false,
            }
        );
        for changed in [
            LinkObservation {
                same_v4: false,
                ..link
            },
            LinkObservation {
                same_adapter: false,
                ..link
            },
            LinkObservation {
                enable_ipv6: true,
                ..link
            },
        ] {
            let plan = link_change(changed);
            assert!(plan.include && !plan.retain && plan.arrived && plan.departed);
        }
        let removed = link_change(LinkObservation {
            ipv4: false,
            ..link
        });
        assert!(!removed.include && !removed.retain && !removed.arrived && removed.departed);
        let first = link_change(LinkObservation {
            prior: false,
            initial: true,
            ..link
        });
        assert!(first.include && !first.arrived && !first.departed && !first.retain);
    }
    #[test]
    fn renewal_and_pressure() {
        assert_eq!(probe(Some(29_999_999), 3, 0, false), Probe::Wait);
        assert_eq!(probe(Some(30_000_000), 3, 0, false), Probe::Send);
        assert_eq!(probe(Some(-1), 4, 7, false), Probe::Queue);
        assert_eq!(probe(None, 4, 8, false), Probe::Reject);
        assert_eq!(probe(None, 4, 1, true), Probe::Reject);
        assert_eq!(outcome(2, false, Some(0)), 3);
        assert_eq!(outcome(2, false, Some(RETRY_US)), 4);
        assert_eq!(outcome(2, true, None), 0);
    }
    #[test]
    fn refresh_without_restarting_transfers() {
        use Endpoint::*;
        assert_eq!(endpoint(false, false, false, false, false), Keep);
        assert_eq!(endpoint(true, false, false, true, true), Keep);
        assert_eq!(endpoint(true, true, true, true, true), Renew);
        assert_eq!(endpoint(true, true, false, true, true), Install);
        assert_eq!(endpoint(true, true, true, false, false), Install);
        assert_eq!(endpoint(true, false, false, true, false), Install);
    }
}

use std::net::{IpAddr, SocketAddr, SocketAddrV6};

pub const DIAL_LIMIT: usize = 8;
const STORED_LIMIT: usize = 4;
const FRESH_US: i64 = 10 * 60 * 1_000_000;

/// Only for an authenticated entry. A beacon or a socket health check
/// cannot extend a group member's proof or supply a fresh file port.
#[derive(Debug, Eq, PartialEq)]
pub struct ProofUse {
    pub route: bool,
    pub file: bool,
    pub host: bool,
    pub port: bool,
    pub renew: bool,
}

pub fn proof_use(proof_us: i64, seen_us: i64, group: bool) -> ProofUse {
    const PORT_US: i64 = 60 * 60 * 1_000_000;
    let file = (0..=FRESH_US).contains(&proof_us);
    // Keep the deployed contact fallback. A group-only recipient never
    // lends an address to a direct contact or a different membership.
    let route = !group || file;
    let host = route && (0..=FRESH_US).contains(&seen_us);
    ProofUse {
        route,
        file,
        host,
        port: host && (0..=PORT_US).contains(&proof_us),
        renew: !file || (group && proof_us >= FRESH_US - 60_000_000),
    }
}

/// A candidate has already been matched to a live, signed peer. Only an
/// authenticated port on a listed interface can displace an existing file
/// route. A peer-wide legacy hint cannot stand in for the interface reply.
#[derive(Clone, Copy, Default)]
pub struct FileCandidate {
    pub listed: bool,
    pub has_port: bool,
    pub group: bool,
    pub ipv4: bool,
    pub binary: bool,
    pub cooling: bool,
}

#[derive(Debug, Eq, PartialEq)]
pub struct FilePlan {
    pub select: bool,
    pub renew: bool,
}

pub fn file_plan(
    candidate: FileCandidate,
    age_us: i64,
    best_us: Option<i64>,
    group_binary: bool,
) -> FilePlan {
    let proof = proof_use(age_us, 0, candidate.group);
    let eligible = candidate.listed
        && candidate.has_port
        && (!group_binary || (candidate.group && candidate.ipv4 && candidate.binary));
    FilePlan {
        select: eligible
            && proof.file
            && (!group_binary || !candidate.cooling)
            && best_us.is_none_or(|best| age_us < best),
        // A temporary PUT failure must not stop re-proof of a connected cable.
        renew: eligible && candidate.group && proof.renew,
    }
}

/// A failed contact PUT may use another proven IPv4 interface. Preserve
/// binary framing and never borrow a group-only authorization.
pub fn contact_file_plan(
    candidate: FileCandidate,
    age_us: i64,
    best_us: Option<i64>,
    require_binary: bool,
) -> bool {
    candidate.ipv4
        && !candidate.group
        && !candidate.cooling
        && (!require_binary || candidate.binary)
        && file_plan(candidate, age_us, best_us, false).select
}

#[cfg(test)]
mod proof_tests {
    use super::*;

    #[test]
    fn contact_failover_keeps_the_protocol_and_binding() {
        let link = FileCandidate {
            listed: true,
            has_port: true,
            ipv4: true,
            binary: true,
            ..Default::default()
        };
        assert!(contact_file_plan(link, 0, None, true));
        assert!(contact_file_plan(link, 4, Some(5), true));
        assert!(!contact_file_plan(link, 4, Some(4), true));
        assert!(!contact_file_plan(link, -1, None, true));
        assert!(!contact_file_plan(link, FRESH_US + 1, None, true));
        let legacy = FileCandidate {
            binary: false,
            ..link
        };
        assert!(contact_file_plan(legacy, 0, None, false));
        assert!(!contact_file_plan(legacy, 0, None, true));
        for invalid in [
            FileCandidate {
                group: true,
                ..link
            },
            FileCandidate {
                ipv4: false,
                ..link
            },
            FileCandidate {
                listed: false,
                ..link
            },
            FileCandidate {
                has_port: false,
                ..link
            },
            FileCandidate {
                cooling: true,
                ..link
            },
        ] {
            assert!(!contact_file_plan(invalid, 0, None, false));
        }
    }

    #[test]
    fn binary_failover_requires_a_live_proof_and_ignores_beacon_order() {
        let link = FileCandidate {
            listed: true,
            has_port: true,
            group: true,
            ipv4: true,
            binary: true,
            cooling: false,
        };
        assert!(file_plan(link, 2, Some(3), true).select);
        assert!(!file_plan(link, 3, Some(3), true).select);
        assert!(!file_plan(link, 4, Some(3), true).select);
        for invalid in [
            FileCandidate {
                listed: false,
                ..link
            },
            FileCandidate {
                has_port: false,
                ..link
            },
            FileCandidate {
                group: false,
                ..link
            },
            FileCandidate {
                ipv4: false,
                ..link
            },
            FileCandidate {
                binary: false,
                ..link
            },
            FileCandidate {
                cooling: true,
                ..link
            },
        ] {
            assert!(!file_plan(invalid, 0, None, true).select);
        }
        let legacy = FileCandidate {
            listed: true,
            has_port: true,
            ..FileCandidate::default()
        };
        assert!(file_plan(legacy, 0, None, false).select);
        for age in [-1, FRESH_US + 1] {
            assert_eq!(
                file_plan(link, age, None, true),
                FilePlan {
                    select: false,
                    renew: true
                }
            );
        }
        let resting = FileCandidate {
            cooling: true,
            ..link
        };
        assert_eq!(
            file_plan(resting, FRESH_US, None, true),
            FilePlan {
                select: false,
                renew: true
            }
        );
    }

    #[test]
    fn a_beacon_cannot_replace_an_authenticated_group_reply() {
        for age in [-1, FRESH_US + 1, i64::MAX] {
            assert_eq!(
                proof_use(age, 0, true),
                ProofUse {
                    route: false,
                    file: false,
                    host: false,
                    port: false,
                    renew: true,
                }
            );
        }
        for age in [0, FRESH_US - 1, FRESH_US] {
            let use_now = proof_use(age, age, true);
            assert!(use_now.route && use_now.file && use_now.host && use_now.port);
            assert_eq!(use_now.renew, age >= FRESH_US - 60_000_000);
        }
        assert!(!proof_use(0, -1, true).host);
        assert!(!proof_use(0, FRESH_US + 1, false).host);
        let contact = proof_use(FRESH_US + 1, 0, false);
        assert!(contact.route && contact.host && contact.port && contact.renew);
        assert!(!contact.file);
        assert!(!proof_use(3_600_000_001, 0, false).port);
    }
}

#[derive(Clone, Copy)]
pub struct DialHost<'a> {
    pub host: &'a str,
    pub port: u16,
    /// Absent for stored addresses. The caller supplies relative time
    /// so the planner never needs a wall clock or a peer identifier.
    pub age_us: Option<i64>,
}

fn address(host: &str, port: u16) -> Option<SocketAddr> {
    let host = host.trim();
    if let Some((ip, zone)) = host.split_once('%') {
        if zone.is_empty() || !zone.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let zone: u32 = zone.parse().ok()?;
        if zone == 0 {
            return None;
        }
        return Some(SocketAddr::V6(SocketAddrV6::new(
            ip.parse().ok()?,
            port,
            0,
            zone,
        )));
    }
    Some(SocketAddr::new(host.parse::<IpAddr>().ok()?, port))
}

/// Prefer a cable-specific proof over the peer's last advertised port.
/// Reserve room for distinct invite routes even during a discovery burst.
/// Keep the newest observations in stable order without sorting the input.
pub fn dial_hints(hosts: &[DialHost<'_>], advertised: [u16; 2]) -> Vec<SocketAddr> {
    let mut ports = advertised;
    let mut stored = Vec::with_capacity(STORED_LIMIT);
    for row in hosts
        .iter()
        .filter(|row| row.age_us.is_none() && row.port != 0)
    {
        let Some(addr) = address(row.host, row.port) else {
            continue;
        };
        let slot = &mut ports[usize::from(addr.is_ipv6())];
        if *slot == 0 {
            *slot = row.port;
        }
        if stored.len() < STORED_LIMIT && !stored.contains(&addr) {
            stored.push(addr);
        }
        if stored.len() == STORED_LIMIT && !ports.contains(&0) {
            break;
        }
    }
    let mut recent = Vec::<(i64, SocketAddr)>::with_capacity(DIAL_LIMIT);
    let room = DIAL_LIMIT - stored.len();
    for row in hosts {
        let Some(age @ 0..=FRESH_US) = row.age_us else {
            continue;
        };
        let Some(mut addr) = address(row.host, 0) else {
            continue;
        };
        let port = if row.port != 0 {
            row.port
        } else {
            ports[usize::from(addr.is_ipv6())]
        };
        if port == 0 {
            continue;
        }
        addr.set_port(port);
        if stored.contains(&addr) {
            continue;
        }
        if let Some(i) = recent.iter().position(|&(_, other)| other == addr) {
            if recent[i].0 <= age {
                continue;
            }
            recent.remove(i);
        }
        let index = recent.partition_point(|(other, _)| *other <= age);
        if index < room {
            if recent.len() == room {
                recent.pop();
            }
            recent.insert(index, (age, addr));
        }
    }
    recent
        .into_iter()
        .map(|(_, addr)| addr)
        .chain(stored)
        .collect()
}

#[cfg(test)]
mod dial_tests {
    use super::*;
    #[test]
    fn address_families_and_link_proofs_never_mix() {
        let stored = DialHost {
            host: "192.0.2.1",
            port: 50,
            age_us: None,
        };
        let link = DialHost {
            host: "169.254.1.1",
            port: 53,
            age_us: Some(5),
        };
        let zone = DialHost {
            host: "fe80::2%4",
            port: 0,
            age_us: Some(3),
        };
        let result = dial_hints(
            &[
                stored,
                link,
                zone,
                DialHost {
                    host: "fe80::2%usb0",
                    ..zone
                },
                DialHost {
                    host: "fe80::2%4294967296",
                    ..zone
                },
                DialHost {
                    host: "169.254.1.2",
                    age_us: Some(-1),
                    ..link
                },
                DialHost {
                    host: "169.254.1.3",
                    age_us: Some(FRESH_US + 1),
                    ..link
                },
                DialHost {
                    age_us: Some(1),
                    ..link
                },
            ],
            [52, 60],
        );
        assert_eq!(
            result.iter().map(ToString::to_string).collect::<Vec<_>>(),
            ["169.254.1.1:53", "[fe80::2%4]:60", "192.0.2.1:50"]
        );
    }

    #[test]
    fn retain_invite_routes_and_bounded_latest_hosts() {
        let hosts: Vec<_> = (1..=24).map(|id| format!("192.0.2.{id}")).collect();
        let rows: Vec<_> = hosts
            .iter()
            .enumerate()
            .map(|(i, host)| DialHost {
                host,
                port: if i < 6 { 90 } else { 0 },
                age_us: (i >= 6).then_some((24 - i) as i64),
            })
            .collect();
        let result = dial_hints(&rows, [0; 2]);
        assert_eq!(result.len(), 8);
        assert_eq!(result[0].to_string(), "192.0.2.24:90");
        assert_eq!(result[3].to_string(), "192.0.2.21:90");
        assert_eq!(result[4].to_string(), "192.0.2.1:90");
    }
}

/// Snapshot relative to the arriving beacon or authenticated probe. Only
/// equality relationships cross the host boundary, never address or peer IDs.
#[derive(Clone, Copy, Default)]
pub struct Lease {
    pub interface: i64,
    pub age_us: i64,
    pub same_device: bool,
    pub same_address: bool,
    pub same_adapter: bool,
    pub proved: bool,
}

pub const MAX_LEASES: usize = 16 * 8;

#[derive(Default, Debug, Eq, PartialEq)]
pub struct Admission {
    pub refresh: Option<usize>,
    pub remove: u128,
}

/// Decide all evictions as one transaction. Refusing an observation cannot
/// relinquish a proven endpoint. Refreshing one preserves its proof's port.
pub fn admit(
    leases: &[Lease],
    interface: i64,
    proved: bool,
    links: usize,
    capacity: usize,
) -> Option<Admission> {
    if leases.len() > MAX_LEASES || links == 0 || capacity == 0 {
        return None;
    }
    let mut plan = Admission::default();
    for (i, row) in leases.iter().enumerate().filter(|(_, l)| l.same_address) {
        if row.same_device && row.interface == interface && row.same_adapter {
            plan.refresh = Some(i);
        } else if proved || (!row.same_device && row.age_us > FRESH_US) {
            plan.remove |= 1 << i;
        } else {
            return None;
        }
    }
    if !proved && plan.refresh.is_some() {
        return Some(plan);
    }
    // A confirmed third address replaces a confirmed address of this peer
    // first. Never evict an unrelated peer just to satisfy the per-peer cap.
    let mut newest: Option<usize> = None;
    for (i, row) in leases.iter().enumerate() {
        if row.interface != interface
            || !row.same_device
            || row.proved != proved
            || Some(i) == plan.refresh
            || plan.remove & (1 << i) != 0
        {
            continue;
        }
        if let Some(old) = newest {
            if leases[old].age_us < row.age_us {
                plan.remove |= 1 << i;
                continue;
            }
            plan.remove |= 1 << old;
        }
        newest = Some(i);
    }
    if plan.refresh.is_some() {
        return Some(plan);
    }
    let retained = leases
        .iter()
        .enumerate()
        .filter(|(i, _)| plan.remove & (1 << i) == 0);
    let local = retained.clone().filter(|(_, l)| l.interface == interface);
    let count = local.clone().count();
    if count == 0 {
        let mut last_seen = Vec::<(i64, i64)>::new();
        for (_, row) in retained {
            if let Some((_, age)) = last_seen.iter_mut().find(|r| r.0 == row.interface) {
                *age = (*age).min(row.age_us);
            } else {
                last_seen.push((row.interface, row.age_us));
            }
        }
        if last_seen.len() >= links {
            if !proved {
                return None;
            }
            let (oldest, _) = last_seen.into_iter().max_by_key(|r| r.1)?;
            for (i, row) in leases.iter().enumerate() {
                if row.interface == oldest {
                    plan.remove |= 1 << i;
                }
            }
        }
    } else if count >= capacity {
        let (oldest, _) = local
            .filter(|(_, l)| proved || !l.proved)
            .max_by_key(|(i, l)| {
                (
                    !l.proved,
                    l.age_us,
                    if l.proved { *i } else { usize::MAX - i },
                )
            })?;
        plan.remove |= 1 << oldest;
    }
    Some(plan)
}

#[cfg(test)]
mod lease_tests {
    use super::*;
    #[test]
    fn address_handoff_requires_expiry_or_proof() {
        let mut rows = [Lease {
            interface: 7,
            proved: true,
            same_address: true,
            age_us: FRESH_US,
            ..Lease::default()
        }];
        assert!(admit(&rows, 7, false, 1, 1).is_none());
        assert_eq!(admit(&rows, 7, true, 1, 1).unwrap().remove, 1);
        rows[0].age_us += 1;
        assert_eq!(admit(&rows, 7, false, 1, 1).unwrap().remove, 1);
        rows[0].same_device = true;
        assert!(admit(&rows, 7, false, 1, 1).is_none());
        rows[0].same_adapter = true;
        assert_eq!(admit(&rows, 7, false, 1, 1).unwrap().refresh, Some(0));
    }
    #[test]
    fn confirmed_promotion_preserves_unrelated_pins() {
        let mut rows = [Lease {
            interface: 2,
            same_device: true,
            proved: true,
            ..Lease::default()
        }; 4];
        rows[0].age_us = 2;
        rows[1].age_us = 1;
        rows[2].same_device = false;
        rows[2].age_us = 100;
        rows[3].same_address = true;
        rows[3].same_adapter = true;
        rows[3].proved = false;
        assert_eq!(
            admit(&rows, 2, true, 1, 4),
            Some(Admission {
                refresh: Some(3),
                remove: 1
            })
        );
        assert_eq!(admit(&rows[..3], 2, true, 1, 3).unwrap().remove, 1);
        assert!(admit(&rows[..3], 2, false, 1, 3).is_none());
        assert!(admit(&rows, 6, false, 1, 4).is_none());
    }
    #[test]
    fn last_slot_and_replacement_use_the_whole_snapshot() {
        let mut rows = [Lease {
            interface: 5,
            proved: true,
            ..Lease::default()
        }; MAX_LEASES];
        for (i, l) in rows.iter_mut().enumerate() {
            l.interface = (i / 8) as i64;
        }
        rows[MAX_LEASES - 1].proved = false;
        assert_eq!(admit(&rows, 15, false, 16, 8).unwrap().remove, 1 << 127);
        assert_eq!(admit(&rows, 16, true, 16, 8).unwrap().remove, 255 << 120);
    }
}
