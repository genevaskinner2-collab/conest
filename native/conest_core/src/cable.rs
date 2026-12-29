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
