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
