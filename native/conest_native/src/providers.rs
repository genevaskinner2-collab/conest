use conest_core::providers::{Submission, plan};

/// Low 32 bits are the timeout in milliseconds, high 32 the piece count.
/// Zero refuses this offer. Only nonnegative values cross the domain boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_plan_v1(sealed_bytes: i64, remaining_ms: i64, slots: i64) -> i64 {
    if sealed_bytes <= 0 || remaining_ms <= 0 || slots <= 0 {
        return 0;
    }
    plan(sealed_bytes as u64, remaining_ms as u64, slots as u64)
        .map_or(0, |p| (i64::from(p.pieces) << 32) | i64::from(p.timeout_ms))
}

/// Milliseconds until another idempotent upload, or -1 to stop.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_retry_v1(submission: i64, attempts: i64, base_ms: i64) -> i64 {
    let submission = match submission {
        0 => Submission::ContentAddressed,
        1 => Submission::Uncertain,
        2 => Submission::Accepted,
        _ => return -1,
    };
    if attempts <= 0 || base_ms < 0 {
        return -1;
    }
    submission
        .retry_ms(attempts as u64, base_ms as u64)
        .map_or(-1, |ms| ms as i64)
}

/// Inspect or advance one submission claim. Bit order: exact descriptor,
/// stable object, provider acceptance, scoped request, matching scope.
#[unsafe(no_mangle)]
pub extern "C" fn conest_provider_claim_v1(flags: i64, free: i64, event: i64) -> i64 {
    use conest_core::providers::{Claim, ClaimAction, ClaimEvent};
    if flags & !31 != 0 || free < 0 {
        return ClaimAction::Blocked as i64;
    }
    let event = match event {
        0 => ClaimEvent::Inspect,
        1 => ClaimEvent::Reserve,
        2 => ClaimEvent::Acknowledge,
        _ => return ClaimAction::Blocked as i64,
    };
    Claim {
        exact: flags & 1 != 0,
        related: flags & 2 != 0,
        accepted: flags & 4 != 0,
        scoped: flags & 8 != 0,
        owner_matches: flags & 16 != 0,
    }
    .decide(free as u64, event) as i64
}

#[cfg(test)]
mod claim_tests {
    use super::conest_provider_claim_v1 as decide;

    #[test]
    fn claim_commands_reject_bad_inputs_and_only_the_owner_can_acknowledge() {
        for args in [(-1, 1, 0), (32, 1, 0), (0, -1, 1), (0, 3, 3), (4, 3, 0)] {
            assert_eq!(decide(args.0, args.1, args.2), 0);
        }
        assert_eq!(decide(0, 3, 1), 5);
        assert_eq!(decide(3, 1, 2), 6);
        assert_eq!(decide(2, 4, 1), 4);
        assert_eq!(decide(7, 0, 0), 3);
        assert_eq!(decide(11, 1, 2), 4);
        assert_eq!(decide(27, 1, 2), 6);
        assert_eq!(decide(31, 0, 0), 3);
    }
}

#[cfg(test)]
mod tests {
    use super::{conest_provider_plan_v1 as plan, conest_provider_retry_v1 as retry};

    #[test]
    fn invalid_arguments_never_open_a_window_or_retry() {
        assert_eq!(plan(131088, 90000, 9), (8 << 32) | 60000);
        assert_eq!(plan(-1, 60000, 8), 0);
        assert_eq!(plan(1, -1, 8), 0);
        assert_eq!(plan(1, 1, -1), 0);
        assert_eq!(retry(0, 2, 300), 600);
        assert_eq!(retry(0, -1, 300), -1);
        assert_eq!(retry(0, 1, -1), -1);
        assert_eq!(retry(0, 4, i64::MAX), 600_000);
        for status in [-1, 1, 2, 3] {
            assert_eq!(retry(status, 1, 300), -1);
        }
    }
}
