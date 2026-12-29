//! Byte admission for one UTC day, traffic class and direction. The caller
//! persists the returned high-water mark before allowing an external handoff.
//! The ceiling applies to both an individual peer and the sum of all peers.
const MIB: u64 = 1 << 20;
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Traffic {
    Held,
    MeteredHistory,
    SteadyHistory,
    FastHistory,
    File,
}

impl Traffic {
    pub fn limit(self) -> u64 {
        match self {
            Self::Held => 0,
            Self::MeteredHistory => 8 * MIB,
            Self::SteadyHistory => 32 * MIB,
            Self::FastHistory => 256 * MIB,
            Self::File => 1024 * MIB,
        }
    }

    /// A once-valid grant can wait behind a write or an occupied route.
    /// Other traffic can spend at a higher rate during that wait. Check
    /// the account again even if its rate has since returned to this one.
    pub fn permits(self, current: Self, day: u32, today: u32, shared: u64) -> bool {
        self == current && today <= day && shared != 0 && shared <= current.limit()
    }

    fn quantum(self) -> u64 {
        match self {
            Self::File => 8 * MIB,
            _ => 64 * 1024,
        }
    }
}

/// Evidence remaining in the current day after a cancellation or before
/// the clock advances again. A funded handoff may have left the process
/// even if its completion callback has yet to run.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Activity {
    Empty,
    Pending,
    Funded,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Checkpoint {
    Keep,
    Hold,
    Capture,
    Restore,
}

/// Fresh ledgers have never charged a byte. A restored record may have
/// replaced a spent day, even when its current balances are zero.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Baseline {
    Fresh,
    Existing,
    Retained,
}

/// Decide which single predecessor to retain. A new date is applied only
/// after byte admission succeeds. None means a reservation was refunded.
pub fn checkpoint(
    day: u32,
    baseline: Baseline,
    today: Option<u32>,
    activity: Activity,
) -> Checkpoint {
    match today {
        None if baseline == Baseline::Retained && activity == Activity::Empty => {
            Checkpoint::Restore
        }
        Some(now) if now < day && baseline != Baseline::Existing => Checkpoint::Hold,
        Some(now)
            if now > day && (baseline == Baseline::Existing || activity == Activity::Funded) =>
        {
            Checkpoint::Capture
        }
        _ => Checkpoint::Keep,
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Admission {
    pub covered: u64,
    pub rollover: bool,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Usage {
    pub spent: u64,
    pub covered: u64,
    pub shared: u64,
}

impl Usage {
    /// A rejected request must not advance the clock or forget a debit.
    /// Only publish a rollover together with a successful reservation.
    pub fn admit(
        self,
        traffic: Traffic,
        bytes: u64,
        day: Option<u32>,
        today: u32,
    ) -> Option<Admission> {
        let rollover = day.is_none_or(|prior| today > prior);
        let usage = if rollover { Self::default() } else { self };
        Some(Admission {
            covered: usage.reserve(traffic, bytes)?,
            rollover,
        })
    }

    /// An existing grant cannot be spent under a stricter policy once
    /// the device or the shared account is over its current allowance.
    /// No implicit refund on a policy change or peer replacement.
    pub fn reserve(self, traffic: Traffic, bytes: u64) -> Option<u64> {
        let cap = traffic.limit();
        if bytes == 0
            || self.spent > self.covered
            || self.covered > self.shared
            || self.shared > cap
        {
            return None;
        }
        let needed = self.spent.checked_add(bytes)?;
        if needed <= self.covered {
            return Some(self.covered);
        }
        let ceiling = cap - (self.shared - self.covered);
        if needed > ceiling {
            return None;
        }
        let batch = traffic.quantum();
        Some((needed.div_ceil(batch) * batch).min(ceiling))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Traffic::*;

    #[test]
    fn only_a_paid_request_can_change_the_day() {
        let spent = Usage {
            spent: 8 * MIB,
            covered: 8 * MIB,
            shared: 8 * MIB,
        };
        assert_eq!(spent.admit(MeteredHistory, 8 * MIB + 1, Some(7), 8), None);
        assert_eq!(spent.admit(MeteredHistory, 1, Some(7), 7), None);
        assert_eq!(spent.admit(MeteredHistory, 1, Some(7), 6), None);
        let renewed = Admission {
            covered: 65536,
            rollover: true,
        };
        assert_eq!(spent.admit(MeteredHistory, 1, Some(7), 8), Some(renewed));
        assert_eq!(
            Usage::default().admit(MeteredHistory, 1, None, 0),
            Some(renewed)
        );
        assert_eq!(
            spent.admit(SteadyHistory, 1, Some(7), 6),
            Some(Admission {
                covered: 8 * MIB + 65536,
                rollover: false
            })
        );
    }

    #[test]
    fn only_a_funded_turn_supersedes_an_earlier_checkpoint() {
        use Activity::*;
        use Checkpoint::*;
        for activity in [Empty, Pending, Funded] {
            for origin in [Baseline::Fresh, Baseline::Existing, Baseline::Retained] {
                let step = |at| checkpoint(7, origin, at, activity);
                assert_eq!(
                    step(Some(6)),
                    if origin == Baseline::Existing {
                        Keep
                    } else {
                        Hold
                    }
                );
                assert_eq!(step(Some(7)), Keep);
                assert_eq!(
                    step(Some(8)),
                    if origin == Baseline::Existing || activity == Funded {
                        Capture
                    } else {
                        Keep
                    }
                );
                assert_eq!(
                    step(None),
                    if origin == Baseline::Retained && activity == Empty {
                        Restore
                    } else {
                        Keep
                    }
                );
            }
        }
    }

    #[test]
    fn handoff_observes_intervening_use_and_clock_correction() {
        let classes = [Held, MeteredHistory, SteadyHistory, FastHistory, File];
        for class in classes {
            for now in classes {
                let allowed = class == now && class != Held;
                assert_eq!(class.permits(now, 77, 77, now.limit()), allowed);
                assert_eq!(class.permits(now, 77, 76, 1), allowed);
                assert!(!class.permits(now, 77, 78, 1));
                assert!(!class.permits(now, 77, 77, now.limit() + 1));
                assert!(!class.permits(now, 77, 77, 0));
            }
        }
    }

    #[test]
    fn small_work_reuses_credit_but_never_bypasses_a_hold() {
        let empty = Usage {
            spent: 0,
            covered: 0,
            shared: 0,
        };
        assert_eq!(empty.reserve(SteadyHistory, 1), Some(65536));
        assert_eq!(empty.reserve(File, 1), Some(8 * MIB));
        let next = Usage {
            spent: 1,
            covered: 65536,
            shared: 65536,
        };
        assert_eq!(next.reserve(SteadyHistory, 65535), Some(65536));
        assert_eq!(next.reserve(Held, 1), None);
        assert_eq!(next.reserve(File, u64::MAX), None);
        assert_eq!(next.reserve(FastHistory, 0), None);
    }

    #[test]
    fn other_peers_and_changes_of_cost_count_against_the_current_limit() {
        let full = Usage {
            spent: 1,
            covered: 2,
            shared: 32 * MIB,
        };
        assert_eq!(full.reserve(SteadyHistory, 2), None);
        assert_eq!(full.reserve(SteadyHistory, 1), Some(2));
        assert_eq!(full.reserve(MeteredHistory, 1), None);
        assert_eq!(full.reserve(FastHistory, 2), Some(65536));
        let tail = Usage {
            spent: 0,
            covered: 0,
            shared: 1024 * MIB - 7,
        };
        assert_eq!(tail.reserve(File, 7), Some(7));
        assert_eq!(tail.reserve(File, 8), None);
    }

    #[test]
    fn invalid_totals_cannot_mint_credit() {
        for u in [
            Usage {
                spent: 1,
                covered: 0,
                shared: 2,
            },
            Usage {
                spent: 1,
                covered: 3,
                shared: 2,
            },
            Usage {
                spent: u64::MAX,
                covered: u64::MAX,
                shared: u64::MAX,
            },
        ] {
            assert_eq!(u.reserve(File, 1), None);
        }
    }
}
