//! Pick one receipt envelope for one already authorized peer and chat.
//! The caller retains the queue, message IDs and the live permission checks.

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Selection {
    Idle,
    Urgent(u32),
    Read,
    Delivered(u32),
}

#[derive(Clone, Copy, Debug)]
pub struct Ready {
    pub deliveries: u32,
    pub reads: u32,
    /// Positions in the peer's bounded urgent queue, in insertion order.
    pub urgent: u64,
    /// A read supersedes its own delivery, even for an urgent message.
    pub covered: u64,
}

impl Ready {
    pub fn next(self, batched: bool, limit: u32) -> Option<Selection> {
        if limit == 0
            || self.urgent.count_ones() > self.deliveries
            || self.covered & !self.urgent != 0
            || self.covered.count_ones() > self.reads
        {
            return None;
        }
        let capacity = if batched { limit } else { 1 };
        let urgent = (self.urgent & !self.covered).count_ones();
        Some(if urgent != 0 {
            Selection::Urgent(urgent.min(capacity))
        } else if self.reads != 0 {
            // Read watermarks are always sent one at a time.
            Selection::Read
        } else if self.deliveries != 0 {
            Selection::Delivered(self.deliveries.min(capacity))
        } else {
            Selection::Idle
        })
    }
}

/// Host authentication, sync scope and quota checks stay live until the
/// final handoff. This planner sees only elapsed times and a queue class.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Kind {
    Receipt,
    Control,
    Completion,
    Sync,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Retry {
    Hold,
    Discard,
    Wait,
    Schedule,
    DispatchCompletion,
    Send,
    Rest,
}

#[derive(Clone, Copy, Debug)]
pub struct RetryEntry {
    pub kind: Kind,
    pub attempts: i64,
    pub waited: i64,
    pub delay: i64,
    pub force: bool,
    pub expired: bool,
    pub held: bool,
    pub resting: bool,
}

impl RetryEntry {
    pub fn plan(self) -> Option<Retry> {
        use Retry::*;
        if self.attempts < 0
            || self.delay < 0
            || ((self.expired || self.held) && self.kind != Kind::Sync)
            || (self.resting && self.kind != Kind::Receipt)
        {
            return None;
        }
        // Force bypasses pacing only. A paused category can still expire.
        if self.kind == Kind::Sync {
            if self.expired {
                return Some(Discard);
            }
            if self.held {
                return Some(Hold);
            }
        } else if self.attempts >= 30 {
            return Some(if self.kind == Kind::Receipt {
                Discard
            } else {
                Hold
            });
        }
        if !self.force && self.waited < self.delay {
            return Some(Wait);
        }
        Some(match self.kind {
            Kind::Receipt if self.resting => Rest,
            Kind::Receipt => Schedule,
            Kind::Completion => DispatchCompletion,
            Kind::Control | Kind::Sync => Send,
        })
    }
}

/// Complete only the worker's own failure epoch. Probes preserve the
/// original deadline on failure. Refusal before handoff refunds the attempt.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Settlement {
    pub restore: bool,
    pub recover: bool,
    pub wake: bool,
    pub rest_us: i64,
}

pub fn settle(
    result: u8,
    current: bool,
    probe: bool,
    retry_us: i64,
    maximum_us: i64,
) -> Option<Settlement> {
    if result > 3 || !(1_000_000..=i64::MAX >> 3).contains(&maximum_us) {
        return None;
    }
    let recover = current && result == 0;
    let rest_us = if !current || probe || result == 0 {
        0
    } else if result == 1 {
        maximum_us
    } else {
        let delay = if retry_us == i64::MIN {
            5_000_000
        } else {
            retry_us
        };
        delay.clamp(1_000_000, maximum_us)
    };
    Some(Settlement {
        restore: result == 2,
        recover,
        wake: recover && probe,
        rest_us,
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn concurrent_refusals_never_borrow_a_peers_deadline() {
        let max = 60_000_000;
        let settle = |outcome, current, recovery, retry| {
            super::settle(outcome, current, recovery, retry, max).unwrap()
        };
        let unsent = settle(2, true, false, 1);
        assert!(unsent.restore);
        assert_eq!(unsent.rest_us, 1_000_000);
        assert_eq!(settle(2, true, false, i64::MIN).rest_us, 5_000_000);
        assert_eq!(settle(3, true, false, i64::MAX).rest_us, max);
        assert_eq!(settle(1, true, false, 1).rest_us, max);
        assert_eq!(settle(1, true, true, 1).rest_us, 0);
        assert!(!settle(0, false, true, 1).wake);
        assert!(settle(0, true, true, 1).wake);
        assert_eq!(settle(2, false, false, 1).rest_us, 0);
    }

    #[test]
    fn force_never_retires_control_content_or_bypasses_sync_and_route_holds() {
        use super::{Kind::*, Retry::*, RetryEntry};
        let row = RetryEntry {
            kind: Receipt,
            attempts: 29,
            waited: 0,
            delay: 1,
            force: true,
            expired: false,
            held: false,
            resting: false,
        };
        assert_eq!(row.plan(), Some(Schedule));
        assert_eq!(
            RetryEntry {
                force: false,
                ..row
            }
            .plan(),
            Some(Wait)
        );
        assert_eq!(
            RetryEntry {
                resting: true,
                ..row
            }
            .plan(),
            Some(Rest)
        );
        assert_eq!(
            RetryEntry {
                attempts: 30,
                ..row
            }
            .plan(),
            Some(Discard)
        );
        assert_eq!(
            RetryEntry {
                kind: Control,
                attempts: 30,
                ..row
            }
            .plan(),
            Some(Hold)
        );
        assert_eq!(
            RetryEntry {
                kind: Completion,
                ..row
            }
            .plan(),
            Some(DispatchCompletion)
        );
        let sync = RetryEntry {
            kind: Sync,
            attempts: 300,
            ..row
        };
        assert_eq!(sync.plan(), Some(Send));
        assert_eq!(RetryEntry { held: true, ..sync }.plan(), Some(Hold));
        assert_eq!(
            RetryEntry {
                held: true,
                expired: true,
                ..sync
            }
            .plan(),
            Some(Discard)
        );
        assert_eq!(
            RetryEntry {
                resting: true,
                ..sync
            }
            .plan(),
            None
        );
    }

    use super::{Ready, Selection::*};

    fn ready(deliveries: u32, reads: u32, urgent: u64, covered: u64) -> Ready {
        Ready {
            deliveries,
            reads,
            urgent,
            covered,
        }
    }

    #[test]
    fn precedence_is_urgent_then_read_then_ordinary() {
        let high = 1 << 63;
        assert_eq!(ready(80, 2, high | 1, 1).next(true, 32), Some(Urgent(1)));
        assert_eq!(ready(80, 2, high | 1, high | 1).next(true, 32), Some(Read));
        assert_eq!(ready(80, 0, 0, 0).next(true, 32), Some(Delivered(32)));
        assert_eq!(ready(0, 0, 0, 0).next(true, 32), Some(Idle));
    }

    #[test]
    fn old_peers_stay_single_and_read_marks_never_batch() {
        assert_eq!(ready(200, 0, u64::MAX, 0).next(false, 32), Some(Urgent(1)));
        assert_eq!(ready(200, 0, u64::MAX, 0).next(true, 32), Some(Urgent(32)));
        assert_eq!(ready(200, 0, 0, 0).next(false, 32), Some(Delivered(1)));
        assert_eq!(ready(80, 0, 0, 0).next(true, 100), Some(Delivered(80)));
        assert_eq!(ready(0, 9, 0, 0).next(true, 100), Some(Read));
    }

    #[test]
    fn malformed_counts_and_masks_never_dispatch() {
        assert_eq!(ready(1, 0, 3, 0).next(true, 32), None);
        assert_eq!(ready(4, 1, 1, 2).next(true, 32), None);
        assert_eq!(ready(4, 1, 3, 3).next(true, 32), None);
        assert_eq!(ready(1, 0, 0, 0).next(true, 0), None);
    }
}

/// The two coordinates belong to one authenticated read. Taking maxima
/// separately invents a receipt that may never have existed.
pub const READ_LIMIT: usize = 8;
pub type ReadPoint = [i64; 2];

pub fn read_covers(points: &[ReadPoint], delivery: ReadPoint) -> bool {
    points
        .iter()
        .any(|at| at[0] >= delivery[0] && at[1] >= delivery[1])
}

/// Keep only genuine, non-dominated observations in arrival order. If a
/// peer sends many mutually unordered readings, discard the oldest. Losing
/// evidence can leave an old delivery unconfirmed but never fabricates a read.
pub fn record_read(
    rows: &mut [ReadPoint; READ_LIMIT],
    used: usize,
    incoming: ReadPoint,
) -> Option<usize> {
    let current = rows.get(..used)?;
    if read_covers(current, incoming) {
        return Some(used);
    }
    let mut kept = 0;
    for i in 0..used {
        let row = rows[i];
        if row[0] > incoming[0] || row[1] > incoming[1] {
            rows[kept] = row;
            kept += 1;
        }
    }
    if kept == READ_LIMIT {
        rows.copy_within(1..READ_LIMIT, 0);
        kept -= 1;
    }
    rows[kept] = incoming;
    Some(kept + 1)
}

#[cfg(test)]
mod read_tests {
    use super::*;

    #[test]
    fn coverage_requires_both_bounds_on_the_same_receipt() {
        for pair in [[[100, 8], [80, 10]], [[80, 10], [100, 8]]] {
            let mut rows = [[0; 2]; READ_LIMIT];
            assert_eq!(record_read(&mut rows, 0, pair[0]), Some(1));
            assert_eq!(record_read(&mut rows, 1, pair[1]), Some(2));
            assert!(read_covers(&rows[..2], [100, 8]));
            assert!(read_covers(&rows[..2], [70, 10]));
            assert!(!read_covers(&rows[..2], [90, 9]));
            assert_eq!(record_read(&mut rows, 2, [75, 9]), Some(2));
            assert_eq!(record_read(&mut rows, 2, [100, 10]), Some(1));
            assert!(read_covers(&rows[..1], [90, 9]));
            assert_eq!(record_read(&mut rows, 1, [100, 10]), Some(1));
        }
    }

    #[test]
    fn bounded_evidence_forgets_only_real_pairs() {
        let mut rows = [[0; 2]; READ_LIMIT];
        let mut count = 0;
        for i in 0..50 {
            count = record_read(&mut rows, count, [i, -i]).unwrap();
        }
        assert_eq!(count, READ_LIMIT);
        assert_eq!(rows[0], [42, -42]);
        assert!(!read_covers(&rows, [41, -41]));
        assert!(!read_covers(&rows, [49, -42]));
        assert_eq!(record_read(&mut rows, count + 1, [0, 0]), None);
    }
}
