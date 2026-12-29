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

/// Microseconds of queued work before and after a capped sync operation.
/// Time is relative to the observation. No wall clock crosses the boundary.
/// A refund requires the caller to own the most recent reservation.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Pace {
    Reserve { max_wait: u64 },
    Refund,
}

impl Pace {
    pub fn remaining(self, busy: u64, bytes: u64, rate: u64) -> Option<u64> {
        const EXACT: u64 = (1 << 53) - 1;
        if bytes == 0 || rate == 0 || busy > EXACT {
            return None;
        }
        let cost = (u128::from(bytes) * 1_000_000).div_ceil(u128::from(rate));
        if cost > u128::from(EXACT) {
            return None;
        }
        let cost = cost as u64;
        match self {
            Self::Reserve { max_wait } if busy <= max_wait && cost <= EXACT - busy => {
                Some(busy + cost)
            }
            Self::Reserve { .. } => None,
            Self::Refund => Some(busy.saturating_sub(cost)),
        }
    }
}

/// Only account sync events use this outbox. Receipts for other users have
/// their own retry limits and never have their creation time refreshed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Event {
    Unknown,
    Control,
    HistoryRequest,
    HistoryPage,
    Digest,
    HistoryWait,
    FileInventory,
    FileQuery,
    GroupMessage,
    TelegramMessage,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Traffic {
    Live,
    History,
    File,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Resume {
    Keep,
    Renew,
    Discard,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Outbox {
    pub traffic: Traffic,
    pub drop_paused: bool,
    pub drop_unconfirmed: bool,
    pub resume: Resume,
    pub expired: bool,
    pub retry_seconds: u32,
}

impl Event {
    pub fn outbox(self, age_us: i64, attempts: u64) -> Outbox {
        use Event::*;
        const HOUR_US: i64 = 3_600_000_000;
        let traffic = match self {
            Unknown | HistoryRequest | HistoryPage | Digest => Traffic::History,
            FileInventory | FileQuery => Traffic::File,
            Control | HistoryWait | GroupMessage | TelegramMessage => Traffic::Live,
        };
        let drop_paused = matches!(self, HistoryPage | FileInventory | FileQuery);
        let drop_unconfirmed = drop_paused || matches!(self, GroupMessage | TelegramMessage);
        // Waits are relative to the original request. A resumed outbox must
        // never start a second delay. Other events get their lifetime back.
        let resume = match self {
            HistoryWait => Resume::Discard,
            _ if age_us > HOUR_US => Resume::Renew,
            _ => Resume::Keep,
        };
        let retry_seconds = match attempts {
            0 | 1 => 5,
            2..=30 => 15,
            31..=148 => 15 * (attempts as u32 - 29),
            _ => 1800,
        };
        Outbox {
            traffic,
            drop_paused,
            drop_unconfirmed,
            resume,
            expired: age_us > 14 * 24 * HOUR_US,
            retry_seconds,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Decision::*;

    #[test]
    fn pacing_checks_wait_before_admission_and_rounds_up() {
        let pace = Pace::Reserve { max_wait: 3_000 };
        assert_eq!(pace.remaining(3_000, 1, 4_000_000), Some(3_001));
        assert_eq!(pace.remaining(3_001, 1, 4_000_000), None);
        assert_eq!(pace.remaining(0, 0, 1), None);
        assert_eq!(pace.remaining(0, 1, 0), None);
        assert_eq!(pace.remaining(0, u64::MAX, 1), None);
        assert_eq!(pace.remaining(0, u64::MAX, u64::MAX), Some(1_000_000));
        assert_eq!(Pace::Refund.remaining(11, 3, 262_144), Some(0));
        assert_eq!(Pace::Refund.remaining(14, 3, 262_144), Some(2));
        let high = Pace::Reserve { max_wait: u64::MAX };
        assert_eq!(high.remaining((1 << 53) - 1, 1, 4_000_000), None);
        assert_eq!(Pace::Refund.remaining(1 << 53, 1, 1), None);
    }

    #[test]
    fn paused_sync_retains_requests_but_not_relative_waits_or_stale_pages() {
        use Event::*;
        let hour = 3_600_000_000;
        let lifetime = 14 * 24 * hour;
        let page = HistoryPage.outbox(0, 0);
        assert!(page.drop_paused && page.drop_unconfirmed);
        assert_eq!(page.traffic, Traffic::History);
        assert_eq!(Unknown.outbox(-1, 0).traffic, Traffic::History);
        for event in [FileInventory, FileQuery] {
            let item = event.outbox(0, 0);
            assert_eq!(item.traffic, Traffic::File);
            assert!(item.drop_paused && item.drop_unconfirmed);
        }
        for event in [GroupMessage, TelegramMessage] {
            let item = event.outbox(0, 0);
            assert!(!item.drop_paused && item.drop_unconfirmed);
        }
        for age in [i64::MIN, 0, hour, hour + 1, lifetime, lifetime + 1] {
            assert_eq!(HistoryWait.outbox(age, 0).resume, Resume::Discard);
            let request = HistoryRequest.outbox(age, 0);
            assert!(!request.drop_paused && !request.drop_unconfirmed);
            assert_eq!(request.resume == Resume::Renew, age > hour);
            assert_eq!(request.expired, age > lifetime);
        }
        for (attempts, delay) in [
            (0, 5),
            (1, 5),
            (2, 15),
            (30, 15),
            (31, 30),
            (148, 1785),
            (149, 1800),
            (u64::MAX, 1800),
        ] {
            assert_eq!(Digest.outbox(0, attempts).retry_seconds, delay);
        }
    }

    #[test]
    fn one_hundred_mb_requires_twenty_four_steady_turns() {
        let pace = Pace::Reserve {
            max_wait: 180_000_000,
        };
        let mut bytes = 100_000_000_u64;
        let mut scheduled = 0;
        let mut busy = 0;
        let mut turns = 0;
        while bytes > 0 {
            let block = bytes.min(4 << 20);
            let next = pace.remaining(busy, block, 256 << 10).unwrap();
            assert_eq!(Pace::Refund.remaining(next, block, 256 << 10), Some(busy));
            scheduled += busy;
            busy = next - busy;
            bytes -= block;
            turns += 1;
        }
        assert_eq!(
            (turns, scheduled, scheduled + busy),
            (24, 368_000_000, 381_469_727)
        );
    }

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
