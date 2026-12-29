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
