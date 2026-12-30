//! A single refill of an ordinary attachment receive window. The caller
//! supplies only currently authorized sources, in preference order. Existing
//! primaries and hedges both occupy slots. No request is started here.

pub const MAX_SOURCES: usize = 4;
pub const MAX_LOAD: u8 = 8;
pub const MAX_PICKS: usize = MAX_SOURCES * MAX_LOAD as usize;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Feedback {
    Ignore,
    Late { millis: u32 },
    ProbeFailed,
    Rest,
}

/// A missed deadline can still hedge that block, but it cannot demote
/// the route if a later request has already proved it works. Failures
/// from the original window share one rest. A subsequent probe consumes
/// the probe allowance without extending the existing cooldown.
pub fn feedback(
    sequence: u64,
    last_success: u64,
    same_round: bool,
    deadline: bool,
    cooling: bool,
) -> Feedback {
    if !same_round || sequence <= last_success {
        return Feedback::Ignore;
    }
    match (deadline, cooling) {
        (true, true) => Feedback::Ignore,
        (true, false) => Feedback::Late { millis: 120_000 },
        (false, true) => Feedback::ProbeFailed,
        (false, false) => Feedback::Rest,
    }
}

#[test]
fn an_older_lease_cannot_overrule_newer_proof() {
    use Feedback::*;
    for deadline in [false, true] {
        for cooling in [false, true] {
            assert_eq!(feedback(1, 2, true, deadline, cooling), Ignore);
            assert_eq!(feedback(2, 2, true, deadline, cooling), Ignore);
            assert_eq!(feedback(3, 2, false, deadline, cooling), Ignore);
        }
    }
    assert_eq!(feedback(3, 2, true, true, true), Ignore);
    assert_eq!(feedback(3, 2, true, true, false), Late { millis: 120_000 });
    assert_eq!(feedback(3, 2, true, false, true), ProbeFailed);
    assert_eq!(feedback(3, 2, true, false, false), Rest);
}

/// An Iroh handoff may share the direct route even when a relay is
/// withheld. The caller must separately enforce the user's permissions.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
pub enum RelayPlan {
    Direct = 0,
    Probe = 1,
    Fallback = 2,
}

pub fn relay_plan(
    lan_usable: bool,
    resting: bool,
    late: bool,
    probe_used: bool,
    last_delivery_age_us: Option<u64>,
) -> RelayPlan {
    const RECENT_US: u64 = 180_000_000;
    if !lan_usable || resting || late {
        RelayPlan::Fallback
    } else if probe_used || last_delivery_age_us.is_some_and(|age| age <= RECENT_US) {
        RelayPlan::Direct
    } else {
        RelayPlan::Probe
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Source {
    pub rate: f64,
    pub load: u8,
    pub measured: bool,
    pub resting: bool,
    pub late: bool,
    pub provider: bool,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Window {
    picks: [u8; MAX_PICKS],
    len: usize,
}

impl Window {
    pub fn picks(&self) -> &[u8] {
        &self.picks[..self.len]
    }
}

impl Source {
    // Prefer timely routes, then late ones, finally one probe on each
    // otherwise idle peer. A cooling provider must wait even if a full
    // peer window or a hedge is requesting another block.
    fn tier(self, capacity: u8, provider_slots: u8) -> Option<u8> {
        if self.load >= capacity || (self.provider && provider_slots == 0) {
            return None;
        }
        if self.resting {
            return (!self.provider && self.load == 0).then_some(2);
        }
        Some(u8::from(self.late))
    }

    fn beats(self, other: Self, probe: bool) -> bool {
        if probe {
            let first = !self.measured && self.load == 0;
            let second = !other.measured && other.load == 0;
            if first != second {
                return first;
            }
        }
        // An unknown prior never outranks an idle measured route.
        if self.measured != other.measured {
            if self.measured && self.load == 0 {
                return true;
            }
            if other.measured && other.load == 0 {
                return false;
            }
        }
        self.rate / (f64::from(self.load) + 1.0) > other.rate / (f64::from(other.load) + 1.0)
    }
}

/// Outbound LAN and Iroh already passed the transfer owner's policy.
/// Resting routes may still carry a fallback when the preferred send fails.
/// Unlike an inbound refill, exclude neither route based on its load.
pub fn second_route_first(first: Source, second: Source) -> Option<bool> {
    if !first.rate.is_finite()
        || first.rate <= 0.0
        || !second.rate.is_finite()
        || second.rate <= 0.0
    {
        return None;
    }
    if first.resting != second.resting {
        return Some(first.resting);
    }
    // A slow handoff already earned a hedge. Give the next block to
    // the timely route even if the old throughput estimate was higher.
    // An actual failure still rests behind a merely late route.
    if !first.resting && first.late != second.late {
        return Some(first.late);
    }
    let probe = !first.resting
        && (!first.measured || first.load > 0)
        && (!second.measured || second.load > 0);
    Some(second.beats(first, probe))
}

#[cfg(test)]
mod route_tests {
    use super::{RelayPlan::*, Source, relay_plan, second_route_first as swap};

    #[test]
    fn one_unproven_probe_never_disables_a_later_fallback() {
        for used in [false, true] {
            for age in [None, Some(0), Some(180_000_000), Some(180_000_001)] {
                for (usable, resting, late) in [
                    (false, false, false),
                    (true, true, false),
                    (true, false, true),
                    (true, true, true),
                ] {
                    assert_eq!(relay_plan(usable, resting, late, used, age), Fallback);
                }
                let expected = match age {
                    Some(0..=180_000_000) => Direct,
                    _ if used => Direct,
                    _ => Probe,
                };
                assert_eq!(relay_plan(true, false, false, used, age), expected);
            }
        }
    }

    #[test]
    fn outbound_keeps_the_fallback_and_chooses_by_proof_load_and_rest() {
        let proven = Source {
            rate: 1.0,
            measured: true,
            ..Source::default()
        };
        let probe = Source {
            rate: 20.0,
            ..Source::default()
        };
        assert_eq!(swap(proven, probe), Some(false));
        assert_eq!(swap(probe, proven), Some(true));
        assert_eq!(swap(proven, proven), Some(false));
        let busy = Source {
            load: 1,
            rate: 80.0,
            ..proven
        };
        let late = Source { late: true, ..busy };
        assert_eq!(swap(late, proven), Some(true));
        assert_eq!(swap(proven, late), Some(false));
        assert_eq!(
            swap(
                late,
                Source {
                    late: true,
                    ..proven
                }
            ),
            Some(false)
        );
        let cooling = Source {
            resting: true,
            ..proven
        };
        assert_eq!(swap(late, cooling), Some(false));
        assert_eq!(swap(cooling, late), Some(true));
        assert_eq!(swap(busy, probe), Some(true));
        assert_eq!(
            swap(
                busy,
                Source {
                    measured: true,
                    ..probe
                }
            ),
            Some(false)
        );
        assert_eq!(
            swap(
                busy,
                Source {
                    resting: true,
                    ..probe
                }
            ),
            Some(false)
        );
        assert_eq!(
            swap(
                Source {
                    resting: true,
                    ..busy
                },
                probe
            ),
            Some(true)
        );
        assert_eq!(
            swap(
                Source {
                    load: u8::MAX,
                    ..busy
                },
                proven
            ),
            Some(true)
        );
        assert_eq!(
            swap(
                proven,
                Source {
                    rate: f64::NAN,
                    ..probe
                }
            ),
            None
        );
    }
}

/// Keep the same stable small-list ordering as RouteStriper, including its
/// idle-route comparison when measured and unmeasured sources are mixed.
fn next(sources: &[Source], capacity: u8, provider_slots: u8, excluded: u8) -> Option<usize> {
    let mut tier = 3;
    let mut probe = false;
    let mut order = [0; MAX_SOURCES];
    let mut n = 0;
    for (i, &source) in sources.iter().enumerate() {
        if excluded & (1 << i) != 0 {
            continue;
        }
        let Some(rank) = source.tier(capacity, provider_slots) else {
            continue;
        };
        if rank < tier {
            tier = rank;
            n = 0;
            probe = rank != 2;
        }
        if rank == tier {
            probe &= !source.measured || source.load > 0;
            order[n] = i;
            n += 1;
        }
    }
    for i in 1..n {
        let index = order[i];
        let mut j = i;
        while j > 0 && sources[index].beats(sources[order[j - 1]], probe) {
            order[j] = order[j - 1];
            j -= 1;
        }
        order[j] = index;
    }
    (n > 0).then_some(order[0])
}

fn remaining(input: &[Source], capacity: u8, provider_limit: u8) -> Option<u8> {
    if input.len() > MAX_SOURCES || !(1..=MAX_LOAD).contains(&capacity) || provider_limit > capacity
    {
        return None;
    }
    let mut provider_slots = provider_limit;
    for source in input {
        if !source.rate.is_finite() || source.rate <= 0.0 || source.load > capacity {
            return None;
        }
        if source.provider {
            provider_slots = provider_slots.checked_sub(source.load)?;
        }
    }
    Some(provider_slots)
}

/// Select a single replacement or hedge. A source already holding this
/// index cannot win again, but its load still counts against all providers.
pub fn choose(input: &[Source], capacity: u8, provider_limit: u8, excluded: u8) -> Option<usize> {
    let slots = remaining(input, capacity, provider_limit)?;
    if excluded >> input.len() != 0 {
        return None;
    }
    next(input, capacity, slots, excluded)
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Backup {
    AwaitPrimary,
    Hedge,
    Recheck(u64),
}

/// A slow primary may borrow one early probe on a cooled backup. Other
/// ranges share that probe and wait at most once until its rest expires.
/// A definitive primary failure always proceeds to the ordinary fallback.
pub fn backup(
    permitted: bool,
    busy: bool,
    failed_probe: bool,
    rechecked: bool,
    remaining_us: u64,
) -> Backup {
    if !permitted || remaining_us > 300_000_000 {
        return Backup::AwaitPrimary;
    }
    if remaining_us == 0 || !(busy || failed_probe) {
        Backup::Hedge
    } else if rechecked {
        Backup::AwaitPrimary
    } else {
        Backup::Recheck(remaining_us)
    }
}

#[test]
fn cooled_backup_probes_are_shared_and_rechecked_once() {
    use Backup::*;
    for (busy, failed) in [(true, false), (false, true), (true, true)] {
        assert_eq!(backup(true, busy, failed, false, 1), Recheck(1));
        assert_eq!(backup(true, busy, failed, true, 1), AwaitPrimary);
        assert_eq!(backup(true, busy, failed, true, 0), Hedge);
        assert_eq!(backup(false, busy, failed, true, 0), AwaitPrimary);
    }
    assert_eq!(backup(true, false, false, false, 30), Hedge);
    assert_eq!(backup(true, false, false, false, 300_000_001), AwaitPrimary);
}

/// A probe may bypass the byte budget, never the concurrent handoff limit.
pub fn may_hedge(
    sent: u64,
    hedged: u64,
    bytes: u64,
    in_flight: u64,
    limit: u64,
    share: f64,
    probing: bool,
) -> bool {
    if in_flight >= limit || bytes == 0 || !(0.0..=1.0).contains(&share) {
        return false;
    }
    if probing {
        return true;
    }
    match (hedged.checked_add(bytes), sent.checked_add(bytes)) {
        (Some(cost), Some(total)) => cost as f64 <= total as f64 * share,
        _ => false,
    }
}

/// Masks use the caller's source order. Held sources can still own active
/// requests, and those requests count toward path and provider limits.
#[derive(Clone, Copy, Debug, Default)]
pub struct WindowLimits {
    pub held: u8,
    pub linked: u8,
    pub max_paths: u8,
    pub retained: u8,
    pub reads_per_account: u8,
}

impl WindowLimits {
    fn valid(self, sources: &[Source]) -> bool {
        (self.held | self.linked | self.retained) >> sources.len() == 0
            && usize::from(self.max_paths) <= MAX_SOURCES
            && self.reads_per_account <= MAX_LOAD
            && sources.iter().enumerate().all(|(index, source)| {
                let invalid = if source.provider {
                    self.linked
                } else {
                    self.retained
                };
                invalid & (1 << index) == 0
            })
    }

    fn exclusions(self, sources: &[Source]) -> u8 {
        let mut excluded = self.held;
        if self.linked == 0 && self.retained == 0 {
            return excluded;
        }
        let mut active = 0u8;
        for (index, source) in sources.iter().enumerate() {
            let bit = 1 << index;
            if source.load > 0 {
                active |= self.linked & bit;
            }
            if source.load >= self.reads_per_account {
                excluded |= self.retained & bit;
            }
        }
        // After a downgrade existing paths drain. At the limit only an
        // already occupied peer may take another request.
        let count = active.count_ones() as u8;
        if count > self.max_paths {
            excluded |= self.linked;
        } else if count == self.max_paths {
            excluded |= self.linked & !active;
        }
        excluded
    }
}

pub fn refill(input: &[Source], capacity: u8, provider_limit: u8) -> Option<Window> {
    refill_with_limits(input, capacity, provider_limit, WindowLimits::default())
}

pub fn refill_with_limits(
    input: &[Source],
    capacity: u8,
    provider_limit: u8,
    limits: WindowLimits,
) -> Option<Window> {
    let mut provider_slots = remaining(input, capacity, provider_limit)?;
    if !limits.valid(input) {
        return None;
    }
    let mut storage = [Source::default(); MAX_SOURCES];
    let sources = &mut storage[..input.len()];
    sources.copy_from_slice(input);
    let mut window = Window::default();
    while let Some(index) = next(
        sources,
        capacity,
        provider_slots,
        limits.exclusions(sources),
    ) {
        window.picks[window.len] = index as u8;
        window.len += 1;
        sources[index].load += 1;
        if sources[index].provider {
            provider_slots -= 1;
        }
    }
    Some(window)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn source(rate: f64) -> Source {
        Source {
            rate,
            ..Default::default()
        }
    }

    #[test]
    fn full_window_is_round_robin_on_ties() {
        let result = refill(&[source(1.0); 4], 8, 0).unwrap();
        assert_eq!(result.picks(), [0, 1, 2, 3].repeat(8));
    }

    #[test]
    fn limited_paths_count_held_work_and_preserve_the_direct_sender() {
        let mut sources = [source(1.0); 4];
        let mut limits = WindowLimits {
            linked: 0b1110,
            max_paths: 1,
            ..Default::default()
        };
        let picks = |rows: &[Source], limits| {
            refill_with_limits(rows, 2, 0, limits)
                .unwrap()
                .picks()
                .to_vec()
        };
        assert_eq!(picks(&sources, limits), [0, 1, 0, 1]);
        sources[2].load = 1;
        assert_eq!(picks(&sources, limits), [0, 0, 2]);
        limits.held = 1 << 2;
        assert_eq!(picks(&sources, limits), [0, 0]);
        sources[1].load = 1;
        limits.held = 0;
        assert_eq!(picks(&sources, limits), [0, 0]);
        limits.max_paths = 2;
        assert_eq!(picks(&sources, limits), [0, 0, 1, 2]);
        limits.max_paths = 0;
        assert_eq!(picks(&sources, limits), [0, 0]);
    }

    #[test]
    fn retained_reads_share_the_provider_window_with_draining_relays() {
        let mut sources = [source(1.0); 3];
        sources[1].provider = true;
        sources[2].provider = true;
        sources[2].load = 2;
        let mut limits = WindowLimits {
            held: 0b101,
            retained: 0b010,
            reads_per_account: 2,
            ..Default::default()
        };
        let picks = |limit, limits| {
            refill_with_limits(&sources, 8, limit, limits)
                .unwrap()
                .picks()
                .to_vec()
        };
        assert_eq!(picks(4, limits), [1, 1]);
        assert_eq!(picks(3, limits), [1]);
        assert_eq!(picks(2, limits), []);
        limits.reads_per_account = 0;
        assert_eq!(picks(4, limits), []);
        limits.held = 1;
        assert_eq!(picks(4, limits), [2, 2]);
    }

    #[test]
    fn idle_measured_then_probe_then_load_adjusted_speed() {
        let mut known = source(3.0);
        known.measured = true;
        assert_eq!(
            refill(&[source(1.0), known], 3, 0).unwrap().picks(),
            [1, 0, 1, 1, 0, 0]
        );
        assert_eq!(
            refill(&[source(100.0), known], 2, 0).unwrap().picks(),
            [1, 0, 0, 1]
        );
    }

    #[test]
    fn hedges_share_provider_limit_and_resting_routes_only_get_one_probe() {
        let mut relay = source(100.0);
        relay.provider = true;
        let mut retained = relay;
        retained.load = 1;
        let mut late = source(1000.0);
        late.late = true;
        let mut resting = source(10000.0);
        resting.resting = true;
        let mixed = [late, relay, retained, resting];
        assert_eq!(refill(&mixed, 3, 2).unwrap().picks(), [1, 0, 0, 0, 3]);
        resting.load = 1;
        assert!(
            refill(&[resting, retained], 3, 1)
                .unwrap()
                .picks()
                .is_empty()
        );
    }

    #[test]
    fn a_cooling_provider_cannot_be_probed_by_refill_or_hedge() {
        let mut provider = source(1024.0);
        provider.provider = true;
        provider.resting = true;
        let mut peer = source(1.0);
        peer.load = 2;
        let full = [peer, provider];
        assert_eq!(choose(&full, 2, 2, 0), None);
        assert!(refill(&full, 2, 2).unwrap().picks().is_empty());
        peer.load = 0;
        peer.resting = true;
        let probing = [peer, provider];
        assert_eq!(choose(&probing, 2, 2, 1), None);
        assert_eq!(refill(&probing, 2, 2).unwrap().picks(), &[0]);
        provider.resting = false;
        assert_eq!(choose(&[peer, provider], 2, 2, 0), Some(1));
    }

    #[test]
    fn excluded_sources_hold_slots_without_becoming_candidates() {
        let mut relay = source(64.0);
        relay.provider = true;
        let mut read = relay;
        read.load = 1;
        let peer = source(1.0);
        let sources = [read, relay, peer];
        assert_eq!(choose(&sources, 4, 1, 1), Some(2));
        assert_eq!(choose(&sources, 4, 2, 1), Some(1));
        assert_eq!(choose(&sources, 4, 1, 5), None);
        assert_eq!(choose(&sources, 4, 2, 8), None);
        assert_eq!(choose(&sources, 4, 2, 7), None);
    }

    #[test]
    fn speculative_bytes_include_the_proposed_handoff() {
        assert!(may_hedge(90, 0, 10, 0, 2, 0.1, false));
        assert!(!may_hedge(89, 0, 10, 0, 2, 0.1, false));
        assert!(may_hedge(0, 0, 10, 1, 2, 0.1, true));
        assert!(!may_hedge(90, 0, 10, 2, 2, 0.1, true));
        assert!(!may_hedge(90, 0, 10, 0, 2, f64::NAN, false));
        assert!(!may_hedge(u64::MAX, 0, 1, 0, 2, 0.1, false));
    }

    #[test]
    fn invalid_load_and_rate_are_rejected() {
        for rate in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            assert!(refill(&[source(rate)], 4, 0).is_none());
        }
        assert!(refill(&[source(1.0); 5], 4, 0).is_none());
        for (capacity, limit) in [(0, 0), (9, 0), (4, 5)] {
            assert!(refill(&[], capacity, limit).is_none());
        }
        let mut provider = source(1.0);
        provider.provider = true;
        provider.load = 3;
        assert!(refill(&[provider; 2], 4, 4).is_none());
        assert!(refill(&[provider], 2, 2).is_none());
    }
}
