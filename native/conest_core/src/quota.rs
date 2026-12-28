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

    fn quantum(self) -> u64 {
        match self {
            Self::File => 8 * MIB,
            _ => 64 * 1024,
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Usage {
    pub spent: u64,
    pub covered: u64,
    pub shared: u64,
}

impl Usage {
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
