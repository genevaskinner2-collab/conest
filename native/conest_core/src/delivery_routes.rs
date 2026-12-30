//! Order the first delivery attempts. The caller supplies distinct permitted
//! endpoints in discovery order. Expired and untested routes are still
//! available for the later probe pass.
pub const LIMIT: usize = 256;
pub const ABSENT: i64 = i64::MIN;
const LOCAL: i64 = 0;
const RELAY: i64 = 2;

#[derive(Clone, Copy)]
#[repr(C)]
pub struct Observation {
    /// LAN, direct internet, relay.
    pub kind: i64,
    pub retry_after_us: i64,
    pub success_us: i64,
    pub healthy_us: i64,
    pub latency_us: i64,
}

impl Observation {
    fn recent(&self, now: i64) -> bool {
        self.success_us != ABSENT
            && self.success_us <= now
            && now.saturating_sub(self.success_us)
                <= if self.kind == LOCAL {
                    30_000_000
                } else {
                    120_000_000
                }
    }

    fn healthy(&self, now: i64) -> bool {
        self.healthy_us != ABSENT
            && self.healthy_us <= now
            && now.saturating_sub(self.healthy_us)
                <= if self.kind == LOCAL {
                    15_000_000
                } else {
                    45_000_000
                }
    }
}

/// A recent store never crowds out an untested direct route. A relay with
/// a cached health probe is usable once all the direct paths are known.
/// The explicit online preference instead keeps the supplied online order.
pub fn preferred(
    rows: &[Observation],
    now: i64,
    online_first: bool,
    out: &mut [u16],
) -> Option<usize> {
    if rows.len() > LIMIT || out.len() < rows.len() {
        return None;
    }
    let mut direct = false;
    let mut unknown = false;
    for r in rows {
        if !(LOCAL..=RELAY).contains(&r.kind) {
            return None;
        }
        if r.retry_after_us <= now && r.kind != RELAY {
            direct = true;
            unknown |= !r.recent(now) && !r.healthy(now);
        }
    }
    let mut count = 0;
    for (i, r) in rows.iter().enumerate() {
        if r.retry_after_us > now {
            continue;
        }
        let keep = if online_first || r.kind == LOCAL {
            true
        } else if r.recent(now) {
            r.kind != RELAY || !direct
        } else {
            r.healthy(now) && (r.kind != RELAY || !unknown)
        };
        if keep {
            out[count] = i as u16;
            count += 1;
        }
    }
    out[..count].sort_unstable_by_key(|&i| {
        let r = rows[i as usize];
        if online_first {
            (i64::from(r.kind == LOCAL), 0, i)
        } else if r.kind == LOCAL {
            (0, 0, i)
        } else if r.recent(now) {
            (1, !r.success_us, i)
        } else {
            (1 + r.kind, r.latency_us, i)
        }
    });
    Some(count)
}

#[cfg(test)]
mod tests {
    use super::*;
    const R: Observation = Observation {
        kind: RELAY,
        retry_after_us: ABSENT,
        success_us: ABSENT,
        healthy_us: ABSENT,
        latency_us: i64::MAX,
    };
    fn rank(rows: &[Observation], now: i64, online: bool) -> Vec<u16> {
        let mut order = [0; LIMIT];
        let n = preferred(rows, now, online, &mut order).unwrap();
        order[..n].to_vec()
    }
    #[test]
    fn wired_priority_and_backoff_at_the_deadline() {
        let rows = [
            Observation { success_us: 0, ..R },
            Observation {
                kind: LOCAL,
                retry_after_us: 1,
                ..R
            },
            R,
        ];
        assert_eq!(rank(&rows, 0, false), [0]);
        assert_eq!(rank(&rows, 1, false), [1]);
        assert_eq!(rank(&rows, 1, true), [0, 2, 1]);
        assert_eq!(rank(&rows, 0, true), [0, 2]);
    }
    #[test]
    fn recent_then_cached_then_probe_without_extending_any_ttl() {
        let cached = Observation {
            healthy_us: 0,
            latency_us: 10,
            ..R
        };
        let mut rows = [
            cached,
            Observation { kind: 1, ..cached },
            Observation {
                kind: 1,
                success_us: -75_000_000,
                ..R
            },
            Observation {
                kind: 1,
                latency_us: 3,
                ..cached
            },
        ];
        assert_eq!(rank(&rows, 45_000_000, false), [2, 3, 1, 0]);
        assert!(rank(&rows, 45_000_001, false).is_empty());
        rows[1].healthy_us = ABSENT;
        assert_eq!(rank(&rows, 10, false), [2, 3]);
        rows[1].retry_after_us = 11;
        assert_eq!(rank(&rows, 10, false), [2, 3, 0]);
    }
    #[test]
    fn clock_correction_excludes_future_evidence_and_respects_retry_deadlines() {
        let future = Observation {
            success_us: 1,
            healthy_us: 1,
            ..R
        };
        assert!(rank(&[future], 0, false).is_empty());
        assert_eq!(rank(&[future], 1, false), [0]);
        let local = Observation {
            kind: LOCAL,
            ..future
        };
        let cached = Observation { healthy_us: 0, ..R };
        assert_eq!(rank(&[cached, local], 0, false), [1]);
        assert_eq!(rank(&[cached, local], 1, false), [1, 0]);
        let limited = Observation {
            retry_after_us: 1,
            ..future
        };
        assert!(rank(&[limited], 0, true).is_empty());
        assert_eq!(rank(&[limited], 1, true), [0]);
        assert!(rank(&[future], i64::MIN, false).is_empty());
        assert!(rank(&[future], i64::MAX, false).is_empty());
    }
    #[test]
    fn newest_success_then_original_order() {
        let prior = Observation {
            success_us: -1,
            ..R
        };
        assert_eq!(
            rank(
                &[prior, Observation { success_us: 1, ..R }, prior],
                3,
                false
            ),
            [1, 0, 2]
        );
        assert_eq!(preferred(&[R], 0, true, &mut []), None);
        assert_eq!(
            preferred(&[Observation { kind: 3, ..R }], 0, false, &mut [0]),
            None
        );
    }
}

/// Discovered transport observation, with no endpoint or account material.
/// Bits 0..3 select a transport, 4..6 the path and 7..8 the policy. Bits
/// 9..12 are resting, near limit, healthy and requires user action.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Candidate {
    pub flags: u64,
    pub rtt_ms: f64,
}

const RANK: [u8; 16] = [0, 10, 15, 60, 32, 50, 5, 30, 31, 50, 50, 40, 20, 33, 34, 35];
const DEFAULT_MS: [f64; 5] = [30., 250., 700., 1500., 60000.];
const SLOW_MS: [f64; 16] = [
    0., 0., 0., 0., 3000., 20000., 0., 0., 0., 20000., 20000., 2000., 2500., 0., 0., 0.,
];

/// Apply preference, recent failures, account pressure, path cost, observed
/// latency and carrier tie-breaks in that order. The caller still checks
/// live adapter ownership and payload limits at handoff.
pub fn transports(rows: &[Candidate], manual: bool, relay: bool, out: &mut [u16]) -> Option<usize> {
    if rows.len() > LIMIT || out.len() < rows.len() {
        return None;
    }
    let mut keys = [(0u8, 0u64, 0u8); LIMIT];
    let mut n = 0;
    for (i, c) in rows.iter().enumerate() {
        let kind = (c.flags & 15) as usize;
        let path = ((c.flags >> 4) & 7) as usize;
        let policy = (c.flags >> 7) & 3;
        if c.flags >> 13 != 0
            || path >= DEFAULT_MS.len()
            || !c.rtt_ms.is_finite()
            || (c.rtt_ms < 0. && c.rtt_ms != -1.)
        {
            return None;
        }
        if c.flags & 2048 == 0
            || policy == 2
            || (!manual && (c.flags & 4096 != 0 || policy == 3))
            || (!relay && path == 2)
        {
            continue;
        }
        let preference = match policy {
            1 => 0,
            0 => 1,
            _ => 2,
        };
        let tier = if kind == 12 { path.max(2) } else { path };
        let cooldown = u8::from(c.flags & 512 != 0);
        let busy = u8::from(c.flags & 1024 != 0);
        let priority = preference << 5 | cooldown << 4 | busy << 3 | (tier as u8);
        let latency = if c.rtt_ms < 0. {
            DEFAULT_MS[path] + SLOW_MS[kind]
        } else {
            c.rtt_ms.max(0.)
        };
        // Non-negative finite doubles sort in the same order as their bits.
        keys[i] = (
            priority,
            if latency == 0. { 0 } else { latency.to_bits() },
            RANK[kind],
        );
        out[n] = i as u16;
        n += 1;
    }
    out[..n].sort_unstable_by_key(|&i| (keys[i as usize], i));
    Some(n)
}

#[cfg(test)]
mod transport_tests {
    use super::*;
    fn route(flags: u64) -> Candidate {
        Candidate {
            flags: flags | 2048,
            rtt_ms: -1.,
        }
    }
    #[test]
    fn account_pressure_and_preference_are_distinct_from_latency() {
        let rows = [
            route(0),
            route(1 + 16 + 1024),
            route(2 + 32),
            route(7 + 48 + 128 + 512),
        ];
        let mut out = [0; 4];
        assert_eq!(transports(&rows, false, true, &mut out), Some(4));
        assert_eq!(out, [3, 0, 2, 1]);
        assert_eq!(transports(&rows, false, false, &mut out), Some(3));
        assert_eq!(&out[..3], &[3, 0, 1]);
    }
    #[test]
    fn measured_and_unmeasured_direct_paths_respect_relay_costs() {
        let mut rows = [route(12 + 16), route(2 + 32), route(7 + 16), route(1 + 16)];
        let mut out = [0; 4];
        assert_eq!(transports(&rows, false, true, &mut out), Some(4));
        assert_eq!(out, [3, 2, 1, 0]);
        rows[2].rtt_ms = 9.;
        rows[0].rtt_ms = 2.;
        assert_eq!(transports(&rows, false, true, &mut out), Some(4));
        assert_eq!(out, [2, 3, 0, 1]);
    }
    #[test]
    fn manual_controls_and_bad_rows_never_admit_disabled_routes() {
        let rows = [
            route(3 + 64 + 4096),
            route(7 + 384),
            route(2 + 256),
            Candidate {
                flags: 0,
                rtt_ms: 1.,
            },
        ];
        let mut out = [0; 4];
        assert_eq!(transports(&rows, false, true, &mut out), Some(0));
        assert_eq!(transports(&rows, true, true, &mut out), Some(2));
        assert_eq!(&out[..2], &[0, 1]);
        assert_eq!(transports(&[route(80)], true, true, &mut out), None);
        assert_eq!(transports(&[route(8192)], true, true, &mut out), None);
    }
}

/// A single set of observations drives message dispatch, transport selection
/// and file striping. Times of day and adapter lifetimes stay with the caller.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Feedback {
    pub rtt_ms: Option<f64>,
    pub throughput: Option<f64>,
    pub samples: u64,
    pub loss: f64,
    pub streak: u8,
}

#[derive(Clone, Copy)]
pub enum Backoff {
    Transport,
    Local,
    Internet,
}

impl Backoff {
    pub fn seconds(self, streak: u8) -> u32 {
        let step = streak.saturating_sub(1);
        match self {
            Self::Transport => (15 << step.min(6)).min(600),
            Self::Local => [5, 15, 30, 60][step.min(3) as usize],
            Self::Internet => [15, 60, 300, 600][step.min(3) as usize],
        }
    }
}

impl Feedback {
    pub fn success(&mut self, rtt_us: Option<u64>, bytes: u64, took_us: u64) {
        fn smooth(old: Option<f64>, sample: f64) -> f64 {
            old.map_or(sample, |value| value * 0.7 + sample * 0.3)
        }
        if let Some(us) = rtt_us {
            self.rtt_ms = Some(smooth(self.rtt_ms, us as f64 / 1000.));
        }
        if bytes != 0 && took_us != 0 {
            let rate = bytes as f64 / (took_us as f64 / 1e6);
            self.throughput = Some(smooth(self.throughput, rate));
            self.samples = self.samples.saturating_add(1);
        }
        self.loss *= 0.8;
        self.streak = 0;
    }

    /// A limiter pause has its own deadline and never reduces path quality.
    pub fn failure(&mut self, plan: Backoff, grow: bool) -> u32 {
        if grow {
            self.loss = self.loss * 0.8 + 0.2;
            self.streak = self.streak.saturating_add(1).min(64);
        }
        plan.seconds(self.streak)
    }
}

#[cfg(test)]
mod feedback_tests {
    use super::*;
    #[test]
    fn paused_and_recovered_paths_keep_their_samples() {
        let mut path = Feedback::default();
        path.success(Some(1500), 2, 0);
        path.success(None, 4000, 1000000);
        assert_eq!(path.rtt_ms, Some(1.5));
        assert_eq!(path.samples, 1);
        assert_eq!(path.failure(Backoff::Internet, true), 15);
        let saved = path;
        path.failure(Backoff::Transport, false);
        assert_eq!(path, saved);
        assert_eq!(path.failure(Backoff::Internet, true), 60);
        path.success(Some(2500), 4000, 500000);
        assert_eq!(path.streak, 0);
        assert_eq!(path.throughput, Some(5200.));
        assert!((path.rtt_ms.unwrap() - 1.8).abs() < 1e-10);
        assert!((path.loss - 0.288).abs() < 1e-10);
    }

    #[test]
    fn repeated_failures_remain_bounded() {
        let mut path = Feedback::default();
        for _ in 0..1000 {
            path.failure(Backoff::Local, true);
        }
        assert_eq!(path.streak, 64);
        assert_eq!(Backoff::Local.seconds(64), 60);
        assert_eq!(Backoff::Internet.seconds(64), 600);
        assert_eq!(Backoff::Transport.seconds(64), 600);
        assert!(path.loss <= 1.);
    }
}

/// New mailboxes start optimistically. The tie index keeps the configured
/// order, including for different protocols with identical history.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct RelayScore {
    pub attempts: u32,
    pub successes: u32,
}

impl RelayScore {
    fn ratio(self) -> (u64, u64) {
        if self.attempts == 0 {
            (1, 1)
        } else {
            (self.successes.into(), self.attempts.into())
        }
    }

    fn poor(self) -> bool {
        self.attempts >= 5 && u64::from(self.successes) * 10 < u64::from(self.attempts) * 3
    }
}

pub fn relay_preference(scores: &[RelayScore], indices: &mut [u16]) -> bool {
    if scores.len() > LIMIT
        || indices.len() != scores.len()
        || scores.iter().any(|r| r.successes > r.attempts)
    {
        return false;
    }
    for (i, dst) in indices.iter_mut().enumerate() {
        *dst = i as u16;
    }
    indices.sort_unstable_by(|a, b| {
        let left = scores[*a as usize];
        let right = scores[*b as usize];
        left.poor()
            .cmp(&right.poor())
            .then_with(|| {
                let (n, d) = left.ratio();
                let (m, k) = right.ratio();
                (m * d).cmp(&(n * k))
            })
            .then_with(|| a.cmp(b))
    });
    true
}

/// A request that started before the last refusal cannot shorten the
/// shared wait, or count as another refusal for the same attempt window.
pub fn relay_refusal(previous_seconds: u32, overlapping: bool) -> u32 {
    if overlapping {
        return 0;
    }
    match previous_seconds {
        0 => 30,
        30 => 60,
        _ => 120,
    }
}

#[cfg(test)]
mod relay_score_tests {
    use super::*;
    #[test]
    fn sample_count_ties_and_cooldown_are_stable() {
        let mut order = [0; 7];
        let rows = [
            (10, 2),
            (4, 0),
            (0, 0),
            (50, 15),
            (10, 3),
            (5, 5),
            (100, 19),
        ]
        .map(|(attempts, successes)| RelayScore {
            attempts,
            successes,
        });
        assert!(relay_preference(&rows, &mut order));
        assert_eq!(order, [2, 5, 3, 4, 1, 0, 6]);
        assert!(!relay_preference(
            &[RelayScore {
                attempts: 0,
                successes: 1
            }],
            &mut [0]
        ));
        assert_eq!(relay_refusal(30, true), 0);
        assert_eq!(relay_refusal(0, false), 30);
        assert_eq!(relay_refusal(30, false), 60);
        assert_eq!(relay_refusal(60, false), 120);
        assert_eq!(relay_refusal(120, false), 120);
    }
}

/// Fresh probes rank by availability, then path class, then smoothed
/// latency. An invitation has two relay slots. The configured tier takes
/// precedence, hidden protocols are excluded, then health and protocol
/// preference apply. The adapter supplies the final label tie order.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Probe {
    pub kind: i64,
    pub available: i64,
    pub latency_us: i64,
    pub protocol: i64,
    pub configured: i64,
}

pub fn rank_probes(rows: &[Probe], invitation: bool, out: &mut [u16]) -> Option<usize> {
    if rows.len() > LIMIT || out.len() < rows.len() {
        return None;
    }
    let mut used = 0usize;
    for (i, row) in rows.iter().enumerate() {
        if !(0..=2).contains(&row.kind)
            || !(0..=5).contains(&row.protocol)
            || !(0..=1).contains(&row.available)
            || !(0..=1).contains(&row.configured)
        {
            return None;
        }
        if invitation && (row.kind != RELAY || row.protocol >= 4) {
            continue;
        }
        out[used] = i as u16;
        used += 1;
    }
    if invitation {
        let rank = |i: &u16| {
            let row = rows[*i as usize];
            let protocol = [0, 1, 3, 2][row.protocol as usize];
            (
                1 - row.configured,
                1 - row.available,
                row.latency_us,
                protocol,
                *i,
            )
        };
        // Linear time for two slots, even with many distinct contacts.
        if used > 2 {
            out[..used].select_nth_unstable_by_key(2, rank);
            used = 2;
        }
        out[..used].sort_unstable_by_key(rank);
    } else {
        out[..used].sort_unstable_by_key(|i| {
            let row = rows[*i as usize];
            (1 - row.available, row.kind, row.latency_us, *i)
        });
    }
    Some(used)
}

#[cfg(test)]
mod probe_tests {
    use super::*;
    #[test]
    fn invite_keeps_configured_and_never_advertises_private_paths() {
        let relay = Probe {
            kind: RELAY,
            available: 1,
            latency_us: 4,
            protocol: 0,
            configured: 0,
        };
        let mut out = [0; 7];
        let mut rows = [
            Probe {
                protocol: 4,
                configured: 1,
                ..relay
            },
            Probe {
                protocol: 5,
                configured: 1,
                ..relay
            },
            Probe {
                available: 0,
                configured: 1,
                ..relay
            },
            Probe {
                protocol: 2,
                ..relay
            },
            Probe {
                protocol: 3,
                ..relay
            },
            Probe { kind: 1, ..relay },
            Probe { kind: 0, ..relay },
        ];
        assert_eq!(rank_probes(&rows, true, &mut out), Some(2));
        assert_eq!(&out[..2], &[2, 4]);
        assert_eq!(rank_probes(&rows, false, &mut out), Some(7));
        assert_eq!(out, [6, 5, 0, 1, 3, 4, 2]);
        rows[0].protocol = 1;
        assert_eq!(rank_probes(&rows, true, &mut out), Some(2));
        assert_eq!(&out[..2], &[0, 2]);
        rows[2].kind = -1;
        assert!(rank_probes(&rows, false, &mut out).is_none());
    }
}

/// Tokens are dense, per-call ordinals. Zero is reserved for unknown
/// identities and pins. The first `sources` rows describe advertised
/// paths, the remainder are distinct locally permitted alternatives.
#[derive(Clone, Copy)]
#[repr(C)]
pub struct RelayAlias {
    pub instance: i64,
    pub key: i64,
    pub micros: i64,
    pub ready: i64,
}

pub fn relay_aliases(rows: &[RelayAlias], sources: usize, out: &mut [u16]) -> Option<usize> {
    let n = rows.len();
    if n > LIMIT || sources > n || out.len() < n - sources {
        return None;
    }
    let mut keys = [0i64; LIMIT + 1];
    let mut count = 0;
    for (i, row) in rows.iter().enumerate() {
        if !(0..=n as i64).contains(&row.instance)
            || !(0..=n as i64).contains(&row.key)
            || !(0..=1).contains(&row.ready)
            || row.micros < 0
        {
            return None;
        }
        if row.instance == 0 || row.key == 0 {
            continue;
        }
        let key = &mut keys[row.instance as usize];
        if i < sources {
            // A failed store still proves which relay was addressed. Two
            // different keys for that instance disqualify every alias.
            if *key == 0 {
                *key = row.key;
            } else if *key != row.key {
                *key = -1;
            }
        } else if row.ready == 1 && row.key == *key {
            out[count] = (i - sources) as u16;
            count += 1;
        }
    }
    out[..count].sort_unstable_by_key(|&i| (rows[sources + i as usize].micros, i));
    Some(count)
}

#[test]
fn alias_requires_matching_key_and_identity_but_not_a_working_original_path() {
    let source = RelayAlias {
        instance: 1,
        key: 1,
        micros: 9,
        ready: 0,
    };
    let allowed = RelayAlias { ready: 1, ..source };
    let mut rows = [
        source,
        RelayAlias { key: 2, ..allowed },
        RelayAlias {
            instance: 2,
            ..allowed
        },
        source,
        allowed,
        RelayAlias {
            micros: 4,
            ..allowed
        },
        allowed,
    ];
    let mut out = [0; 6];
    assert_eq!(relay_aliases(&rows, 1, &mut out), Some(3));
    assert_eq!(&out[..3], &[4, 3, 5]);
    assert_eq!(relay_aliases(&rows, 2, &mut out), Some(0));
    assert_eq!(relay_aliases(&rows, 8, &mut out), None);
    rows[0].instance = -1;
    assert_eq!(relay_aliases(&rows, 1, &mut out), None);
}

/// One delivery's fallback schedule, low nibble first. Route discovery,
/// sealing and actual sends are asynchronous. The schedule itself never
/// changes during a handoff, even if a dial completes out of order.
pub fn delivery_pass(options: u32) -> Option<u64> {
    const LAN: u64 = 1;
    const RESCUE: u64 = 2;
    const ADAPTERS: u64 = 3;
    const DIRECT: u64 = 4;
    const RELAY: u64 = 5;
    const ALIASES: u64 = 6;
    const PROBES: u64 = 7;
    const FORCED: u64 = 8;
    const DEFERRED_LEGACY: u64 = 9;
    const DEFERRED_ADAPTERS: u64 = 10;
    if options >= 512 {
        return None;
    }
    let registry = options & 1 != 0;
    let first = registry && options & 2 != 0;
    let legacy = options & 4 != 0;
    let lan = legacy && options & 8 != 0;
    let direct = legacy && options & 16 != 0;
    let relay = legacy && options & 32 != 0;
    let advertised_relay = legacy && options & 64 != 0;
    let force = options & 128 != 0;
    let deferred = options & 256 != 0;
    let mut plan = 0;
    let mut shift = 0;
    let mut step = |enabled, op: u64| {
        if enabled {
            plan |= op << shift;
            shift += 4;
        }
    };
    // A caller asking for the registry first spends its single ordinary
    // attempt here. Expensive failed dials don't repeat after local routes.
    step(first, ADAPTERS);
    step(lan, LAN);
    step(!first && registry && relay && !direct, RESCUE);
    step(registry && !first, ADAPTERS);
    step(direct, DIRECT);
    step(relay, RELAY);
    step(advertised_relay, ALIASES);
    step(legacy, PROBES);
    step(legacy && force, FORCED);
    step(legacy && deferred, DEFERRED_LEGACY);
    step(registry && deferred, DEFERRED_ADAPTERS);
    Some(plan)
}

#[test]
fn fallback_spends_each_route_tier_once_and_never_admits_a_disabled_adapter() {
    for flags in 0..512 {
        let mut steps = delivery_pass(flags).unwrap();
        let mut mask = 0u32;
        while steps != 0 {
            let code = steps & 15;
            let bit = 1u32 << code;
            assert_eq!(mask & bit, 0);
            mask |= bit;
            if code == 3 || code == 10 {
                assert_ne!(flags & 1, 0);
            } else {
                assert_ne!(flags & 4, 0);
            }
            if code >= 9 {
                assert_ne!(flags & 256, 0);
            }
            steps >>= 4;
        }
        assert_eq!(mask & 8 != 0, flags & 1 != 0);
    }
    assert_eq!(delivery_pass(511), Some(0xa98765413));
    assert_eq!(delivery_pass(511 - 2 - 16), Some(0xa98765321));
    assert_eq!(delivery_pass(512), None);
}

/// Adapter masks follow the stable transport kind ordinals. Keep a paused
/// dial available when no permitted alternative can actually take the send.
/// The two high result bits describe opportunistic LAN overlap and using
/// a proven store before repeating a previously failed cold dial.
pub fn adapter_pass(auto: u32, preferred: u32, live: u32, allowed: u32, flags: u32) -> Option<u32> {
    const LAN: u32 = 1;
    const IROH: u32 = 2;
    const STORE: u32 = 4;
    if (auto | preferred | live | allowed) > 0xffff || auto & preferred != 0 || flags >= 8192 {
        return None;
    }
    let background = flags & 1 != 0;
    let probe = flags & 2 != 0;
    let paused = flags & 4 != 0;
    let extra = flags & 8 != 0;
    let alternative = flags & 16 != 0;
    let text = flags & 32 != 0;
    let deferred = flags & 64 != 0;
    let first = flags & 128 != 0;
    let explicit = flags & 256 != 0;
    let cold = flags & 512 != 0;
    let automatic_power = flags & 1024 != 0;
    let unmetered = flags & 2048 != 0;
    let sleeping_peer = flags & 4096 != 0;

    let mut admitted = (auto | preferred) & allowed & live;
    if background
        && !probe
        && paused
        && (extra || alternative || admitted & !(LAN | IROH | STORE) != 0)
    {
        admitted &= !IROH;
    }
    let overlap = text && !deferred && admitted == IROH;
    let rescue = overlap
        && !first
        && !explicit
        && cold
        && automatic_power
        && unmetered
        && !sleeping_peer
        && preferred == 0
        && auto & STORE != 0;
    Some(admitted | (u32::from(overlap) << 16) | (u32::from(rescue) << 17))
}

#[test]
fn resting_dial_follows_current_permitted_routes_and_explicit_tests() {
    let background = 1 | 4;
    assert_eq!(adapter_pass(6, 8, 10, 2, background), Some(2));
    assert_eq!(adapter_pass(6, 8, 10, 10, background), Some(8));
    assert_eq!(adapter_pass(6, 8, 10, 10, background | 2), Some(10));
    assert_eq!(adapter_pass(6, 8, 10, 2, background | 8), Some(0));
    let rescue = 32 | 512 | 1024 | 2048;
    assert_eq!(adapter_pass(6, 0, 2, 6, rescue), Some(0x30002));
    for veto in [128, 256, 4096] {
        assert_eq!(adapter_pass(6, 0, 2, 6, rescue | veto), Some(0x10002));
    }
    assert_eq!(adapter_pass(6, 0, 2, 6, rescue | 64), Some(2));
    assert_eq!(adapter_pass(6, 0, 2, 4, rescue), Some(0));
    assert_eq!(adapter_pass(6, 4, 2, 6, 0), None);
}

/// Project both directions from one immutable snapshot. The incoming mask
/// depends only on the two connectivity settings. Outgoing frames must also
/// pass the content-specific LAN or online policy and this send's exclusions.
/// An Internet socket shares the online policy with a relay but is direct.
pub fn delivery_paths(flags: u32) -> Option<u32> {
    if flags >> 14 != 0 {
        return None;
    }
    const LAN: u32 = 1;
    const SOCKET: u32 = 2;
    const STORE: u32 = 4;
    let lan = flags & 3 == 3;
    let online = flags & 12 == 12;
    let mut inbound = if lan { LAN } else { 0 };
    if online {
        inbound |= SOCKET | STORE;
    }
    // Policies are automatic, preferred, disabled, ask before use.
    let mut outbound = inbound & !(flags >> 8);
    if flags & 0x20 != 0 {
        outbound &= !LAN;
    }
    if flags & 0x80 != 0 {
        outbound &= !(SOCKET | STORE);
    }
    if flags & 0x800 == 0 {
        outbound &= !STORE;
    }
    let iroh_relay = online && flags & 0x3800 == 0x3800;
    Some(inbound | (outbound << 3) | (u32::from(iroh_relay) << 6))
}

#[cfg(test)]
mod path_tests {
    use super::delivery_paths;
    #[test]
    fn disabled_paths_cannot_be_restored_by_preferences_or_retries() {
        for flags in 0..16384 {
            let paths = delivery_paths(flags).unwrap();
            let lan = flags & 1 != 0 && flags & 2 != 0;
            let online = flags & 4 != 0 && flags & 8 != 0;
            for k in 0..3 {
                let enabled = if k == 0 { lan } else { online };
                let policy = (flags >> if k == 0 { 4 } else { 6 }) & 3;
                let send = enabled
                    && policy <= 1
                    && (k != 2 || flags & 2048 != 0)
                    && flags & (256 << k) == 0;
                assert_eq!(paths & (1 << k) != 0, enabled);
                assert_eq!(paths & (8 << k) != 0, send);
            }
            assert_eq!(paths & 64 != 0, online && flags >> 11 == 7);
        }
        assert_eq!(delivery_paths(16384), None);
        assert_eq!(delivery_paths(u32::MAX), None);
    }
}
