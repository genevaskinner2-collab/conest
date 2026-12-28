//! Own-device resource plans. A single input snapshot yields consistent
//! permissions for live events, history pages and file blocks.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Speed {
    Steady,
    Fast,
    Paused,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Decision {
    Steady,
    Fast,
    Paused,
    Cold,
    LowBattery,
    Saver,
    UnconfirmedFast,
    MeteredFast,
    MeteredFile,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Resources {
    pub speed: Speed,
    pub confirmed: bool,
    pub cold: bool,
    pub foreground: bool,
    pub charging: bool,
    pub metered: bool,
    pub battery_low: bool,
    pub saver: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Plan {
    pub live: Decision,
    pub history: Decision,
    pub file: Decision,
}

impl Resources {
    pub fn plan(self) -> Plan {
        use Decision::*;
        let live = match self.speed {
            Speed::Steady => Steady,
            Speed::Fast => Fast,
            Speed::Paused => Paused,
        };
        let history = if self.speed == Speed::Paused {
            Paused
        } else if self.cold && !self.foreground && (!self.charging || self.metered) {
            Cold
        } else if self.battery_low && !self.charging {
            LowBattery
        } else if self.saver && !self.charging {
            Saver
        } else if self.speed == Speed::Steady {
            Steady
        } else if !self.confirmed {
            UnconfirmedFast
        } else if self.metered {
            MeteredFast
        } else {
            Fast
        };
        let file = match history {
            Steady | UnconfirmedFast | MeteredFast if self.metered => MeteredFile,
            other => other,
        };
        Plan {
            live,
            history,
            file,
        }
    }
}

/// Number of days to include per category, with zero meaning disabled
/// and 255 meaning unrestricted. The order follows the wire categories.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Scope(pub [u8; 6]);

impl Scope {
    pub fn intersect(self, other: Self) -> Self {
        Self(std::array::from_fn(|i| self.0[i].min(other.0[i])))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Decision::*;

    #[test]
    fn resources_never_bypass_a_hold_or_grant_unconfirmed_fast() {
        for speed in [Speed::Steady, Speed::Fast, Speed::Paused] {
            for bits in 0..128 {
                let input = Resources {
                    speed,
                    confirmed: bits & 1 != 0,
                    cold: bits & 2 != 0,
                    foreground: bits & 4 != 0,
                    charging: bits & 8 != 0,
                    metered: bits & 16 != 0,
                    battery_low: bits & 32 != 0,
                    saver: bits & 64 != 0,
                };
                let plan = input.plan();
                if speed == Speed::Paused {
                    assert_eq!([plan.live, plan.history, plan.file], [Paused; 3]);
                    continue;
                }
                assert!(matches!(plan.live, Steady | Fast));
                if input.cold && !input.foreground && (!input.charging || input.metered) {
                    assert_eq!(plan.history, Cold);
                }
                if !input.charging && (input.battery_low || input.saver) {
                    assert!(matches!(plan.history, Cold | LowBattery | Saver));
                }
                if input.metered {
                    assert!(matches!(plan.file, Cold | LowBattery | Saver | MeteredFile));
                } else {
                    assert_eq!(plan.history, plan.file);
                }
                if plan.history == Fast {
                    assert!(speed == Speed::Fast && input.confirmed && !input.metered);
                }
            }
        }
    }

    #[test]
    fn category_limits_never_expand_across_a_pair() {
        let a = Scope([30, 0, 7, 255, 0, 255]);
        let b = Scope([7, 90, 255, 255, 255, 0]);
        assert_eq!(a.intersect(b), Scope([7, 0, 7, 255, 0, 0]));
        assert_eq!(a.intersect(b), b.intersect(a));
        assert_eq!(a.intersect(a), a);
    }
}
