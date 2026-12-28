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

#[cfg(test)]
mod tests {
    use super::*;
    use Action::*;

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
