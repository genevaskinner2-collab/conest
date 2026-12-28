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

#[cfg(test)]
mod tests {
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
