//! A single refill of an ordinary attachment receive window. The caller
//! supplies only currently authorized sources, in preference order. Existing
//! primaries and hedges both occupy slots. No request is started here.

pub const MAX_SOURCES: usize = 4;
pub const MAX_LOAD: u8 = 8;
pub const MAX_PICKS: usize = MAX_SOURCES * MAX_LOAD as usize;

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
    // otherwise idle route in cooldown. A provider budget is shared.
    fn tier(self, capacity: u8, provider_slots: u8) -> Option<u8> {
        if self.load >= capacity || (self.provider && provider_slots == 0) {
            return None;
        }
        if self.resting {
            return (self.load == 0).then_some(2);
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
        self.rate / (self.load + 1) as f64 > other.rate / (other.load + 1) as f64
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

pub fn refill(input: &[Source], capacity: u8, provider_limit: u8) -> Option<Window> {
    let mut provider_slots = remaining(input, capacity, provider_limit)?;
    let mut storage = [Source::default(); MAX_SOURCES];
    let sources = &mut storage[..input.len()];
    sources.copy_from_slice(input);
    let mut window = Window::default();
    while let Some(index) = next(sources, capacity, provider_slots, 0) {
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
