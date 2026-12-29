//! Retry decisions for the encrypted pending-forward queue. No destination,
//! payload or permission crosses this boundary. The owner must acquire a
//! current, single-use authorization immediately before each dispatch.
const LIFETIME_US: u64 = 7 * 24 * 60 * 60 * 1_000_000;
const MAX_ATTEMPTS: u8 = 40;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Action {
    Hold,
    Try,
    Expire,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Pending {
    /// None when the clock is behind the stored receipt time.
    pub age_us: Option<u64>,
    pub attempts: u8,
    /// Whole elapsed seconds. The retry cutoffs are exact whole seconds.
    pub since_attempt_secs: Option<u16>,
}

impl Pending {
    pub fn action(self) -> Action {
        let Some(age_us) = self.age_us else {
            return Action::Hold;
        };
        // At the exact lifetime boundary a v1 request is still valid.
        if age_us > LIFETIME_US {
            return Action::Expire;
        }
        // Never issue a malformed restored row. Let it age out normally.
        if self.attempts >= MAX_ATTEMPTS {
            return Action::Hold;
        }
        if let Some(elapsed) = self.since_attempt_secs {
            let wait = (15_u16 << self.attempts.min(6)).min(600);
            if elapsed < wait {
                return Action::Hold;
            }
        }
        Action::Try
    }
}

pub const MAX_PENDING: usize = 500;

/// Replace sender ordinals in first-appearance order with a permutation of
/// due row indices. Start at the sender interrupted by the last drain. Each
/// round takes one row per sender, preserving the original per-sender order.
/// Validation finishes before any writes. Work and storage are linear.
pub fn retry_order(rows: &mut [u16], first: usize) -> bool {
    if rows.is_empty() || rows.len() > MAX_PENDING {
        return false;
    }
    const END: u16 = u16::MAX;
    let mut heads = [END; MAX_PENDING];
    let mut tails = [END; MAX_PENDING];
    let mut next = [END; MAX_PENDING];
    let mut count = 0;
    for (index, &ordinal) in rows.iter().enumerate() {
        let sender = usize::from(ordinal);
        if sender > count {
            return false;
        }
        if sender == count {
            heads[sender] = index as u16;
            count += 1;
        } else {
            next[usize::from(tails[sender])] = index as u16;
        }
        tails[sender] = index as u16;
    }
    if first >= count {
        return false;
    }

    // The unread suffix holds one slot for each nonempty queue. A sender
    // returns to the tail only when it has another row to offer.
    for (i, slot) in rows[..count].iter_mut().enumerate() {
        *slot = ((first + i) % count) as u16;
    }
    let mut end = count;
    for i in 0..rows.len() {
        let ordinal = rows[i];
        let head = &mut heads[usize::from(ordinal)];
        rows[i] = *head;
        *head = next[usize::from(*head)];
        if *head != END {
            rows[end] = ordinal;
            end += 1;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use Action::*;

    #[test]
    fn retry_rounds_preserve_fifo_and_resume_with_the_interrupted_sender() {
        let mut rows = [0, 0, 1, 2, 1, 2, 0, 3];
        assert!(retry_order(&mut rows, 2));
        assert_eq!(rows, [3, 7, 0, 2, 5, 1, 4, 6]);
        for senders in [1, 2, 19, 20, 21, 40, 499, 500] {
            let mut queue = [0; MAX_PENDING];
            for (i, slot) in queue.iter_mut().enumerate() {
                *slot = (i % senders) as u16;
            }
            assert!(retry_order(&mut queue, senders - 1));
            let mut expected = (0..MAX_PENDING).collect::<Vec<_>>();
            expected.sort_by_key(|i| (i / senders, (i + 1) % senders));
            assert!(queue.iter().map(|&i| usize::from(i)).eq(expected));
        }
    }

    #[test]
    fn malformed_sender_sequences_do_not_touch_the_input() {
        for (mut slots, first) in [
            (vec![], 0),
            (vec![0; MAX_PENDING + 1], 0),
            (vec![0, 1, 3], 0),
            (vec![0, 0, 1], 2),
            (vec![0, 1, u16::MAX], 0),
        ] {
            let original = slots.clone();
            assert!(!retry_order(&mut slots, first));
            assert_eq!(slots, original);
        }
    }

    #[test]
    fn exact_expiry_and_backward_clock_never_create_permission() {
        let mut row = Pending {
            age_us: Some(0),
            attempts: 0,
            since_attempt_secs: None,
        };
        assert_eq!(row.action(), Try);
        row.age_us = Some(LIFETIME_US);
        assert_eq!(row.action(), Try);
        row.age_us = Some(LIFETIME_US + 1);
        assert_eq!(row.action(), Expire);
        row.age_us = None;
        assert_eq!(row.action(), Hold);
    }

    #[test]
    fn retry_is_due_at_the_cutoff_and_capped_at_ten_minutes() {
        let mut row = Pending {
            age_us: Some(3_600_000_000),
            attempts: 0,
            since_attempt_secs: None,
        };
        for attempts in 0..MAX_ATTEMPTS {
            row.attempts = attempts;
            let seconds = [15, 30, 60, 120, 240, 480]
                .get(usize::from(attempts))
                .copied()
                .unwrap_or(600);
            row.since_attempt_secs = Some(seconds - 1);
            assert_eq!(row.action(), Hold);
            row.since_attempt_secs = Some(seconds);
            assert_eq!(row.action(), Try);
        }
    }

    #[test]
    fn invalid_counts_do_not_dispatch_or_prevent_expiry() {
        for attempts in [40, 63, 255] {
            let mut row = Pending {
                age_us: Some(0),
                attempts,
                since_attempt_secs: None,
            };
            assert_eq!(row.action(), Hold);
            row.age_us = Some(u64::MAX);
            assert_eq!(row.action(), Expire);
        }
    }
}
