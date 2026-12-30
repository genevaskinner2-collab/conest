//! One private forwarding decision for the signed device list. The runtime
//! owns account sessions and live authorization. This module receives no
//! identifiers, addresses, payloads, timestamps or credentials.

pub const MAX_HOLDERS: usize = 16;
pub const CARRIERS: u8 = 0b111;
const REACH_WINDOW_SECONDS: u16 = 15 * 60;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Candidate {
    /// Local registrations that have a confirmed address on this peer.
    pub reachable: u8,
    /// Routes allowed for this content at both endpoints.
    pub policy: u8,
    /// Current holder choices on this device.
    pub enabled: u8,
    pub relay: u8,
    /// A near-limit account or cooling path loses priority while keeping
    /// its ordinary chance to send when no better path is available.
    pub busy: u8,
    /// An eligible non-carrier adapter or legacy endpoint is present.
    pub other_route: bool,
    pub failing: bool,
    /// Rank supplied by the existing gateway election, including its
    /// deterministic tie break. Smaller values rank higher.
    pub gateway_rank: u8,
    /// Round up, retaining the exact freshness cutoff.
    pub heard_ago_seconds: Option<u16>,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Plan {
    pub carriers: [u8; MAX_HOLDERS],
    /// No winner preserves the caller's existing contact order.
    pub first: Option<usize>,
}

/// Prefer an explicitly chosen, healthy relay on an admitted carrier.
/// Otherwise use the highest ranked fresh gateway. Ties keep input order.
/// The remaining candidates keep their original order in either case.
pub fn plan(candidates: &[Candidate]) -> Option<Plan> {
    if candidates.len() > MAX_HOLDERS {
        return None;
    }
    let mut result = Plan::default();
    let mut best = u8::MAX;
    for (index, row) in candidates.iter().enumerate() {
        let masks = row.reachable | row.policy | row.enabled | row.relay | row.busy;
        if masks & !CARRIERS != 0
            || row.relay & !row.enabled != 0
            || row.gateway_rank as usize >= MAX_HOLDERS
        {
            return None;
        }
        let admitted = row.reachable & row.policy & row.enabled;
        result.carriers[index] = admitted;
        // A fresh observation describes this sibling's path to the
        // destination. It cannot make our own busy carrier available.
        // Keep the admitted bits so the ordinary fallback can still use it.
        if row.failing || (admitted & !row.busy == 0 && !row.other_route) {
            continue;
        }
        let rank = if admitted & row.relay & !row.busy != 0 {
            0
        } else if row
            .heard_ago_seconds
            .is_some_and(|age| age <= REACH_WINDOW_SECONDS)
        {
            1 + row.gateway_rank
        } else {
            continue;
        };
        if rank < best {
            result.first = Some(index);
            best = rank;
        }
    }
    Some(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn relay() -> Candidate {
        Candidate {
            reachable: CARRIERS,
            policy: CARRIERS,
            enabled: CARRIERS,
            relay: 1,
            ..Candidate::default()
        }
    }

    #[test]
    fn permission_requires_all_three_layers_on_the_same_account() {
        for reachable in 0..=CARRIERS {
            for policy in 0..=CARRIERS {
                for enabled in 0..=CARRIERS {
                    let result = plan(&[Candidate {
                        reachable,
                        policy,
                        enabled,
                        relay: enabled,
                        ..Candidate::default()
                    }])
                    .unwrap();
                    let admitted = reachable & policy & enabled;
                    assert_eq!(result.carriers[0], admitted);
                    assert_eq!(result.first, (admitted != 0).then_some(0));
                }
            }
        }
    }

    #[test]
    fn busy_or_failed_relay_yields_priority_and_retains_ordinary_fallback() {
        let fresh = Candidate {
            other_route: true,
            heard_ago_seconds: Some(REACH_WINDOW_SECONDS),
            gateway_rank: 5,
            ..Candidate::default()
        };
        let mut chosen = relay();
        assert_eq!(plan(&[fresh, chosen, chosen]).unwrap().first, Some(1));
        chosen.busy = 1;
        let result = plan(&[chosen, fresh]).unwrap();
        assert_eq!(result.first, Some(1));
        assert_eq!(result.carriers[0], CARRIERS);
        chosen.busy = 0;
        chosen.failing = true;
        assert_eq!(plan(&[chosen, fresh]).unwrap().first, Some(1));
        let blocked = Candidate {
            other_route: false,
            ..fresh
        };
        assert_eq!(plan(&[chosen, blocked]).unwrap().first, None);
    }

    #[test]
    fn busy_carriers_cannot_regain_priority_from_a_fresh_report() {
        let direct = Candidate {
            other_route: true,
            gateway_rank: 5,
            heard_ago_seconds: Some(0),
            ..Candidate::default()
        };
        for enabled in 0..=CARRIERS {
            for busy in 0..=CARRIERS {
                for other_route in [false, true] {
                    let candidate = Candidate {
                        enabled,
                        busy,
                        relay: enabled,
                        other_route,
                        heard_ago_seconds: Some(0),
                        ..relay()
                    };
                    let available = other_route || enabled & !busy != 0;
                    let result = plan(&[candidate, direct]).unwrap();
                    assert_eq!(result.first, Some(usize::from(!available)));
                    assert_eq!(result.carriers[0], enabled);
                    assert_eq!(plan(&[candidate]).unwrap().first, available.then_some(0));
                }
            }
        }
    }

    #[test]
    fn rank_never_replaces_freshness_or_an_available_route() {
        let mut rows = [Candidate::default(); MAX_HOLDERS];
        for (i, row) in rows.iter_mut().enumerate() {
            row.gateway_rank = (MAX_HOLDERS - 1 - i) as u8;
            row.other_route = true;
            row.heard_ago_seconds = Some(0);
        }
        assert_eq!(plan(&rows).unwrap().first, Some(15));
        rows[15].heard_ago_seconds = Some(REACH_WINDOW_SECONDS + 1);
        rows[14].other_route = false;
        rows[13].heard_ago_seconds = None;
        assert_eq!(plan(&rows).unwrap().first, Some(12));
        assert_eq!(plan(&[]), Some(Plan::default()));
    }

    #[test]
    fn unsupported_masks_or_overfull_lists_fail_closed() {
        assert_eq!(plan(&[relay(); MAX_HOLDERS + 1]), None);
        for bad in [
            Candidate {
                enabled: 6,
                ..relay()
            },
            Candidate { busy: 8, ..relay() },
            Candidate {
                gateway_rank: 16,
                ..relay()
            },
        ] {
            assert_eq!(plan(&[relay(), bad]), None);
        }
    }
}
