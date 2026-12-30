//! A power or settings event yields the complete delivery and upkeep plan.
//! The caller can switch networks without another power read or native call.

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Setting {
    Balanced,
    Eco,
    Fast,
    Cold,
    Automatic,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Cost {
    Unmetered,
    Metered,
    Roaming,
    Offline,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Mode {
    Unconstrained,
    Limited,
    Saver,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Budget {
    Full,
    Reduced,
    Eco,
    Cold,
    Saver,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Fanout {
    Single,
    Escalating,
    All,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Power {
    pub has_battery: Option<bool>,
    pub charging: Option<bool>,
    pub percent: Option<u8>,
    pub saver: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Resources {
    pub setting: Setting,
    pub phone: bool,
    pub fixed: Option<Mode>,
    pub power: Power,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Plan {
    pub mode: Mode,
    pub budget: Budget,
    /// Upper bound. Sending a copy still requires peer support and large
    /// groups escalate even when a direct conversation could use all routes.
    pub fanout: Fanout,
    pub quiet_foreground: bool,
    pub quiet_background: bool,
    pub periodic: bool,
}

impl Resources {
    pub fn effective(self) -> Setting {
        if self.setting != Setting::Automatic {
            return self.setting;
        }
        let battery = self.power.has_battery == Some(true) && self.power.charging == Some(false);
        if self.fixed.is_none() && (self.phone || battery) {
            Setting::Cold
        } else {
            Setting::Balanced
        }
    }

    pub fn plan(self, cost: Cost) -> Plan {
        let expensive = matches!(cost, Cost::Metered | Cost::Roaming);
        let power = self.power;
        let discharging = power.has_battery != Some(false) && power.charging == Some(false);
        let mode = match self.fixed {
            Some(mode) => mode,
            None if power.saver || (discharging && power.percent.is_some_and(|p| p < 20)) => {
                Mode::Saver
            }
            None if expensive => Mode::Limited,
            None if power.has_battery == Some(false) || power.charging == Some(true) => {
                Mode::Unconstrained
            }
            None => Mode::Limited,
        };
        let setting = self.effective();
        let mode = if mode == Mode::Limited && setting == Setting::Fast && !expensive {
            Mode::Unconstrained
        } else {
            mode
        };
        let budget = match (mode, setting) {
            (Mode::Saver, _) => Budget::Saver,
            (_, Setting::Cold) => Budget::Cold,
            (Mode::Limited, Setting::Eco) => Budget::Eco,
            (Mode::Limited, _) => Budget::Reduced,
            (Mode::Unconstrained, _) => Budget::Full,
        };
        let fanout = match budget {
            Budget::Saver | Budget::Cold | Budget::Eco => Fanout::Single,
            Budget::Reduced => Fanout::Escalating,
            Budget::Full => Fanout::All,
        };
        let quiet = mode != Mode::Saver && cost != Cost::Offline;
        Plan {
            mode,
            budget,
            fanout,
            quiet_foreground: quiet,
            quiet_background: quiet && cost != Cost::Metered,
            periodic: mode == Mode::Unconstrained && quiet,
        }
    }
}

/// Live transport capabilities are supplied by the registry. A refusal at
/// any of the three layers can only narrow a data route. Receipt and
/// control traffic still obey the caller's independent transport policy.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ContentRoutes {
    pub all: u32,
    pub bulk: u32,
    pub direct: u32,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Payload {
    Control,
    Ordinary,
    File,
    LargeFile,
}

impl ContentRoutes {
    pub fn allowed(self, payload: Payload, device: u32, contact: u32, peer: u32) -> Option<u32> {
        let denied = device | contact | peer;
        if self.all == 0 || (self.bulk | denied) & !self.all != 0 || self.direct & !self.bulk != 0 {
            return None;
        }
        let eligible = match payload {
            Payload::Control => return Some(self.all),
            Payload::Ordinary => self.all,
            Payload::File => self.bulk,
            Payload::LargeFile => self.direct,
        };
        Some(eligible & !denied)
    }
}

#[cfg(test)]
mod route_tests {
    use super::{ContentRoutes, Payload::*};

    #[test]
    fn refusals_only_narrow_and_cannot_turn_a_carrier_into_a_file_route() {
        let routes = ContentRoutes {
            all: 15,
            bulk: 7,
            direct: 3,
        };
        for device in 0..16 {
            for contact in 0..16 {
                for peer in 0..16 {
                    let keep = !(device | contact | peer);
                    assert_eq!(routes.allowed(Control, device, contact, peer), Some(15));
                    assert_eq!(
                        routes.allowed(Ordinary, device, contact, peer),
                        Some(15 & keep)
                    );
                    assert_eq!(routes.allowed(File, device, contact, peer), Some(7 & keep));
                    assert_eq!(
                        routes.allowed(LargeFile, device, contact, peer),
                        Some(3 & keep)
                    );
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LAPTOP: Resources = Resources {
        setting: Setting::Automatic,
        phone: false,
        fixed: None,
        power: Power {
            has_battery: Some(true),
            charging: Some(false),
            percent: Some(20),
            saver: false,
        },
    };

    #[test]
    fn automatic_tracks_charging_and_phone_without_overriding_the_user() {
        let mut r = LAPTOP;
        assert_eq!(r.effective(), Setting::Cold);
        assert_eq!(r.plan(Cost::Unmetered).budget, Budget::Cold);
        r.power.charging = Some(true);
        assert_eq!(r.effective(), Setting::Balanced);
        assert_eq!(r.plan(Cost::Unmetered).fanout, Fanout::All);
        r.phone = true;
        assert_eq!(r.effective(), Setting::Cold);
        r.setting = Setting::Balanced;
        assert_eq!(r.effective(), Setting::Balanced);
        r.setting = Setting::Automatic;
        r.fixed = Some(Mode::Limited);
        assert_eq!(r.effective(), Setting::Balanced);
    }

    #[test]
    fn low_power_never_enables_copies_or_quiet_work() {
        for setting in [
            Setting::Automatic,
            Setting::Cold,
            Setting::Balanced,
            Setting::Eco,
            Setting::Fast,
        ] {
            for cost in [Cost::Unmetered, Cost::Metered, Cost::Roaming, Cost::Offline] {
                let mut r = Resources { setting, ..LAPTOP };
                for (saver, percent) in [(true, Some(99)), (false, Some(19)), (true, None)] {
                    r.power.saver = saver;
                    r.power.percent = percent;
                    r.power.has_battery = None;
                    let plan = r.plan(cost);
                    assert_eq!(plan.budget, Budget::Saver);
                    assert_eq!(plan.fanout, Fanout::Single);
                    assert!(!plan.quiet_foreground && !plan.quiet_background && !plan.periodic);
                }
            }
        }
    }

    #[test]
    fn fast_is_limited_on_expensive_paths_and_offline_never_probes() {
        let fast = Resources {
            setting: Setting::Fast,
            ..LAPTOP
        };
        let full = fast.plan(Cost::Unmetered);
        assert!(full.periodic && full.quiet_background && full.quiet_foreground);
        for cost in [Cost::Metered, Cost::Roaming] {
            let plan = fast.plan(cost);
            assert_eq!(plan.mode, Mode::Limited);
            assert_eq!(plan.fanout, Fanout::Escalating);
            assert!(!plan.periodic && plan.quiet_foreground);
        }
        assert!(!fast.plan(Cost::Metered).quiet_background);
        let offline = fast.plan(Cost::Offline);
        assert!(!offline.quiet_foreground && !offline.quiet_background && !offline.periodic);
    }
}

/// Independent of network quality and availability. A hard refusal at either
/// layer always wins, and a preferred path never authorizes an ask-only one.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum RoutePolicy {
    Automatic,
    Preferred,
    Disabled,
    Ask,
}

impl RoutePolicy {
    pub fn combine(self, contact: Self) -> Self {
        use RoutePolicy::*;
        match (self, contact) {
            (Disabled, _) | (_, Disabled) => Disabled,
            (Ask, _) | (_, Ask) => Ask,
            (Preferred, _) | (_, Preferred) => Preferred,
            _ => Automatic,
        }
    }

    fn from_pair(bits: u64) -> Self {
        use RoutePolicy::*;
        [Automatic, Preferred, Disabled, Ask][bits as usize & 3]
    }
}

/// Packed two-bit choices in host transport order. A policy may be queried
/// before registration, but it never expands the content admission mask.
#[derive(Clone, Copy)]
pub struct TransportPlan {
    pub count: u32,
    pub eligible: u32,
    pub online: u32,
    pub lan: u32,
    pub device: u64,
    pub contact: u64,
}

impl TransportPlan {
    pub fn resolve(self, lan_enabled: bool, online_enabled: bool) -> Option<u64> {
        if !(1..=31).contains(&self.count)
            || (self.eligible | self.online | self.lan) >> self.count != 0
            || self.online & self.lan != 0
            || (self.device | self.contact) >> (2 * self.count) != 0
        {
            return None;
        }
        let mut allowed = self.eligible;
        if !lan_enabled {
            allowed &= !self.lan;
        }
        if !online_enabled {
            allowed &= !self.online;
        }
        let mut result = 0;
        for i in 0..self.count {
            let at = i * 2;
            let resolved = if allowed & (1 << i) == 0 {
                RoutePolicy::Disabled
            } else {
                RoutePolicy::from_pair(self.device >> at)
                    .combine(RoutePolicy::from_pair(self.contact >> at))
            };
            result |= (resolved as u64) << at;
        }
        Some(result)
    }
}

#[cfg(test)]
mod policy_tests {
    use super::*;
    #[test]
    fn disabled_and_manual_only_cannot_be_raised_to_automatic() {
        let routes = TransportPlan {
            count: 16,
            eligible: 65535,
            online: 2,
            lan: 1,
            device: 0xffaa5500,
            contact: 0xe4e4e4e4,
        };
        assert_eq!(routes.resolve(true, true), Some(0xefaa_e5e4));
        assert_eq!(routes.resolve(false, false), Some(0xefaa_e5ea));
        let blocked = TransportPlan {
            eligible: 0,
            ..routes
        };
        assert_eq!(blocked.resolve(true, true), Some(0xaaaa_aaaa));
        assert_eq!(
            TransportPlan {
                online: 3,
                ..routes
            }
            .resolve(true, true),
            None
        );
        assert_eq!(
            TransportPlan {
                count: 32,
                ..routes
            }
            .resolve(true, true),
            None
        );
    }
}

/// The same microsecond clock is used for both reasons to leave cold mode.
/// An ordinary check includes a retry pass and takes priority on a tie.
pub fn next_cold_wake(
    check: Option<i64>,
    retry: Option<i64>,
    last_wake: i64,
    spacing: i64,
    retry_round: u32,
) -> Option<i64> {
    let Some(requested) = retry else { return check };
    let multiplier = (1_i64 << retry_round.min(5)).min(30);
    let earliest = last_wake.saturating_add(spacing.max(0).saturating_mul(multiplier));
    let due = requested.max(earliest);
    Some(check.map_or(due, |at| at.min(due)))
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ColdPolicy {
    Idle,
    AlwaysOn,
    Off,
    Exempt,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ColdAction {
    Keep,
    Start,
    Stop,
    Recheck(i64),
}

/// A live hold outranks idleness, never an explicit refusal. An in-use
/// route gets a bounded grace period, including the final short interval.
impl ColdPolicy {
    pub fn reconcile(
        self,
        up: bool,
        held: bool,
        in_use: bool,
        age: i64,
        cap: i64,
        step: i64,
    ) -> ColdAction {
        use ColdAction::*;
        match self {
            Self::Exempt => Keep,
            Self::Off => {
                if up {
                    Stop
                } else {
                    Keep
                }
            }
            Self::AlwaysOn => {
                if up {
                    Keep
                } else {
                    Start
                }
            }
            Self::Idle if held => {
                if up {
                    Keep
                } else {
                    Start
                }
            }
            Self::Idle if !up => Keep,
            Self::Idle if in_use && age < cap && step > 0 => Recheck(step.min(cap - age)),
            Self::Idle => Stop,
        }
    }
}

#[cfg(test)]
mod cold_tests {
    use super::*;
    #[test]
    fn wake_cadence_respects_pending_work_and_regular_checks() {
        assert_eq!(next_cold_wake(None, None, 100, 60, 0), None);
        assert_eq!(next_cold_wake(Some(170), Some(90), 100, 60, 0), Some(160));
        assert_eq!(next_cold_wake(Some(170), Some(90), 100, 60, 1), Some(170));
        assert_eq!(next_cold_wake(None, Some(99), 100, 60, 99), Some(1900));
        assert_eq!(next_cold_wake(None, Some(2200), 100, 60, 5), Some(2200));
        assert_eq!(
            next_cold_wake(None, Some(0), i64::MAX - 1, i64::MAX, 7),
            Some(i64::MAX)
        );
    }

    #[test]
    fn existing_transfers_get_bounded_grace_but_cannot_override_off() {
        use ColdAction::*;
        use ColdPolicy::*;
        assert_eq!(Idle.reconcile(true, false, true, 95, 100, 10), Recheck(5));
        assert_eq!(Idle.reconcile(true, false, true, 100, 100, 10), Stop);
        assert_eq!(Idle.reconcile(false, false, true, 0, 100, 10), Keep);
        assert_eq!(Idle.reconcile(false, true, false, 0, 100, 10), Start);
        assert_eq!(Off.reconcile(true, true, true, 0, 100, 10), Stop);
        assert_eq!(Exempt.reconcile(true, false, false, 0, 0, 0), Keep);
        assert_eq!(AlwaysOn.reconcile(false, false, false, 0, 0, 0), Start);
    }
}

#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub enum PollTraffic {
    Quiet,
    Pushed,
    Relayed,
}

#[derive(Debug, Copy, Clone)]
pub struct PollState {
    pub foreground: bool,
    pub busy: bool,
    pub android: bool,
    pub background_allowed: bool,
    pub cold: bool,
    pub receipt_due: bool,
    pub factor: u32,
    pub traffic: PollTraffic,
}

/// Poll and heartbeat intervals in milliseconds. Delivery of user-visible
/// work keeps its latency budget even on battery. Only a recent transfer
/// over a polled mailbox needs the 250ms fallback.
impl PollState {
    pub fn cadence(self) -> (Option<u32>, u32) {
        use PollTraffic::*;
        let factor = self.factor.clamp(1, 8);
        let heartbeat = match (self.foreground, self.android, self.busy) {
            (true, _, true) => 60_000,
            (true, _, false) => 180_000,
            (false, true, _) => 600_000 * factor,
            (false, false, _) => 180_000 * factor,
        };
        let poll = match self.traffic {
            _ if self.cold => None,
            Relayed => Some(250),
            Pushed => Some(5000),
            Quiet if self.foreground => Some(if self.busy { 5000 } else { 15_000 }),
            Quiet if self.android && !self.background_allowed => None,
            Quiet if self.android => Some(30_000 * factor),
            Quiet if self.receipt_due => Some(5000),
            Quiet => Some(15_000 * factor),
        };
        (poll, heartbeat)
    }
}

/// Update a relay's non-waiting round trip estimate in microseconds.
/// A timeout is a lower bound. A delayed subscription is never a sample.
pub fn relay_estimate(previous: u64, sample: Option<u64>) -> u64 {
    match sample {
        Some(duration) if previous == 0 => duration.max(1),
        Some(duration) => previous.div_ceil(2).saturating_add(duration.div_ceil(2)),
        None => previous.max(fetch_timeout(previous)),
    }
}

pub fn fetch_timeout(estimate: u64) -> u64 {
    estimate.saturating_mul(3).clamp(4_000_000, 15_000_000)
}

#[cfg(test)]
mod poll_tests {
    use super::*;
    #[test]
    fn push_and_cold_suppress_the_fast_poll() {
        let mut state = PollState {
            foreground: false,
            busy: false,
            android: false,
            background_allowed: true,
            cold: false,
            receipt_due: false,
            factor: 8,
            traffic: PollTraffic::Quiet,
        };
        assert_eq!(state.cadence(), (Some(120_000), 1_440_000));
        state.receipt_due = true;
        assert_eq!(state.cadence().0, Some(5000));
        state.android = true;
        assert_eq!(state.cadence(), (Some(240_000), 4_800_000));
        state.background_allowed = false;
        assert_eq!(state.cadence().0, None);
        state.traffic = PollTraffic::Relayed;
        assert_eq!(state.cadence().0, Some(250));
        state.traffic = PollTraffic::Pushed;
        assert_eq!(state.cadence().0, Some(5000));
        state.cold = true;
        assert_eq!(state.cadence().0, None);
    }

    #[test]
    fn relay_deadline_adapts_to_missing_replies_and_recovery() {
        assert_eq!(fetch_timeout(0), 4_000_000);
        let first = relay_estimate(0, None);
        assert_eq!(fetch_timeout(first), 12_000_000);
        assert_eq!(fetch_timeout(relay_estimate(first, None)), 15_000_000);
        assert_eq!(relay_estimate(101, Some(103)), 103);
        assert_eq!(
            fetch_timeout(relay_estimate(first, Some(400_000))),
            6_600_000
        );
    }
}

/// A separate streak belongs to each waiting fetch or push subscription.
/// The caller owns the route and only publishes an acknowledgement after
/// the durable batch and the relay's lease acknowledgement succeed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RelayFeedback {
    Empty { elapsed_us: u64 },
    SlowConsumer,
    OutstandingLease,
    Acknowledged,
}

/// Return a bounded streak and retry delay in seconds. A retained lease
/// neither proved recovery nor caused another slow-consumer cut-off.
pub fn relay_retry(previous: u8, event: RelayFeedback) -> (u8, u8) {
    match event {
        RelayFeedback::Empty { elapsed_us } if elapsed_us < 1_000_000 => {
            let step = previous.min(4);
            (step + 1, (1u8 << step).min(10))
        }
        RelayFeedback::SlowConsumer => {
            let step = previous.min(5);
            (step + 1, (2u8 << step).min(60))
        }
        RelayFeedback::OutstandingLease => (previous.min(6), 0),
        RelayFeedback::Empty { .. } | RelayFeedback::Acknowledged => (0, 0),
    }
}

#[cfg(test)]
mod retry_tests {
    use super::{RelayFeedback::*, relay_retry};

    #[test]
    fn instant_empty_waits_stop_after_a_real_wait() {
        let mut count = 0;
        for expected in [1, 2, 4, 8, 10, 10, 10] {
            let (next, wait) = relay_retry(
                count,
                Empty {
                    elapsed_us: 999_999,
                },
            );
            assert_eq!(wait, expected);
            count = next;
        }
        assert_eq!(count, 5);
        assert_eq!(
            relay_retry(
                count,
                Empty {
                    elapsed_us: 1_000_000
                }
            ),
            (0, 0)
        );
    }

    #[test]
    fn contention_does_not_clear_slow_consumer_pressure() {
        let mut count = 0;
        for expected in [2, 4, 8, 16, 32, 60, 60, 60] {
            let (next, wait) = relay_retry(count, SlowConsumer);
            assert_eq!(wait, expected);
            assert_eq!(relay_retry(next, OutstandingLease), (next, 0));
            count = next;
        }
        assert_eq!(count, 6);
        assert_eq!(relay_retry(count, Acknowledged), (0, 0));
        assert_eq!(relay_retry(u8::MAX, SlowConsumer), (6, 60));
    }
}

/// Select one of two mailbox watchers. The first ready transport for each
/// distinct host wins in configured order. If there are too few ready
/// hosts, wake only at the earliest deadline that can fill this slot.
///
/// Each row is an opaque host ordinal and a nonnegative delay in micros.
/// Positive results are one-based indexes, negative results are waits,
/// zero means no timer is necessary.
pub fn relay_watch(routes: &[[i64; 2]], slot: usize) -> Option<i64> {
    if slot > 1 {
        return None;
    }
    let mut first: Option<(i64, usize, i64)> = None;
    let mut second: Option<(i64, usize, i64)> = None;
    for (index, &[host, delay]) in routes.iter().enumerate() {
        if host < 0 || delay < 0 {
            return None;
        }
        let row = (delay, index, host);
        if first.is_none_or(|x| row < x) {
            if first.is_some_and(|x| x.2 != host) {
                second = first;
            }
            first = Some(row);
        } else if first.is_some_and(|x| x.2 != host) && second.is_none_or(|x| row < x) {
            second = Some(row);
        }
    }
    Some(match if slot == 0 { first } else { second } {
        None => 0,
        Some((0, index, _)) => index as i64 + 1,
        Some((delay, _, _)) => -delay,
    })
}

#[cfg(test)]
mod watcher_tests {
    use super::*;
    #[test]
    fn address_changes_can_swap_the_two_hosts() {
        assert_eq!(relay_watch(&[], 0), Some(0));
        assert_eq!(relay_watch(&[[2, 0], [2, 0]], 1), Some(0));
        assert_eq!(relay_watch(&[[2, 0], [1, 0], [2, 0]], 1), Some(2));
        let routes = [[4, 800], [3, 500], [1, 400], [3, 100], [3, 0], [4, 200]];
        assert_eq!(relay_watch(&routes, 0), Some(5));
        assert_eq!(relay_watch(&routes, 1), Some(-200));
        assert_eq!(relay_watch(&[[0, -1]], 0), None);
        assert_eq!(relay_watch(&[[0, 0]], 2), None);
    }

    #[test]
    fn matches_sorted_unique_hosts() {
        let mut seed = 7u32;
        for len in 0..96 {
            let routes: Vec<_> = (0..len)
                .map(|_| {
                    seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                    [i64::from(seed % 9), i64::from((seed >> 10) % 4)]
                })
                .collect();
            let mut rows: Vec<_> = routes.iter().enumerate().collect();
            rows.sort_by_key(|(_, r)| r[1]);
            let mut seen = std::collections::BTreeSet::new();
            rows.retain(|(_, r)| seen.insert(r[0]));
            for slot in 0..=1 {
                let expected =
                    rows.get(slot).map_or(
                        0,
                        |&(i, row)| {
                            if row[1] == 0 { i as i64 + 1 } else { -row[1] }
                        },
                    );
                assert_eq!(relay_watch(&routes, slot), Some(expected));
            }
        }
    }
}
