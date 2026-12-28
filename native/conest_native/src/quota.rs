use conest_core::quota::{Traffic, Usage};

fn traffic(class: i64) -> Option<Traffic> {
    Some(match class {
        0 => Traffic::Held,
        1 => Traffic::MeteredHistory,
        2 => Traffic::SteadyHistory,
        3 => Traffic::FastHistory,
        4 => Traffic::File,
        _ => return None,
    })
}

const MAX_DAY: i64 = 100_000_000;
const ROLLOVER: i64 = 1 << 32;

/// Returns the byte coverage in the low word. Bit 32 authorizes retiring
/// the previous day's ledger. -1 denies the request, -2 rejects bad input.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_quota_v2(
    class: i64,
    spent: i64,
    covered: i64,
    shared: i64,
    bytes: i64,
    day: i64,
    today: i64,
) -> i64 {
    let Some(rate) = traffic(class) else {
        return -2;
    };
    if spent < 0
        || covered < spent
        || shared < covered
        || bytes <= 0
        || !(-1..=MAX_DAY).contains(&day)
        || !(0..=MAX_DAY).contains(&today)
    {
        return -2;
    }
    Usage {
        spent: spent as u64,
        covered: covered as u64,
        shared: shared as u64,
    }
    .admit(rate, bytes as u64, u32::try_from(day).ok(), today as u32)
    .map_or(-1, |grant| {
        grant.covered as i64 | if grant.rollover { ROLLOVER } else { 0 }
    })
}

/// Check the rate and total immediately before an external handoff.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_quota_permit_v1(
    booked: i64,
    current: i64,
    day: i64,
    today: i64,
    shared: i64,
) -> i64 {
    let (Some(rate), Some(now)) = (traffic(booked), traffic(current)) else {
        return -2;
    };
    if !(0..=MAX_DAY).contains(&day) || !(0..=MAX_DAY).contains(&today) || shared < 0 {
        return -2;
    }
    i64::from(rate.permits(now, day as u32, today as u32, shared as u64))
}

/// New durable coverage, -1 for no allowance, -2 for an invalid command.
/// One bounded, stateless leaf call. No retained allocations.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_quota_v1(
    class: i64,
    spent: i64,
    covered: i64,
    shared: i64,
    bytes: i64,
) -> i64 {
    let Some(traffic) = traffic(class) else {
        return -2;
    };
    if spent < 0 || covered < 0 || shared < 0 || bytes <= 0 {
        return -2;
    }
    Usage {
        spent: spent as u64,
        covered: covered as u64,
        shared: shared as u64,
    }
    .reserve(traffic, bytes as u64)
    .map_or(-1, |v| v as i64)
}

#[cfg(test)]
mod tests {
    use super::conest_sync_quota_v1 as admit;

    #[test]
    fn rollover_and_handoff_validate_day_and_amount() {
        use super::{
            ROLLOVER, conest_sync_quota_permit_v1 as permits, conest_sync_quota_v2 as request,
        };
        let cap = 8 << 20;
        assert_eq!(request(1, cap, cap, cap, 1, 1, 1), -1);
        assert_eq!(request(1, cap, cap, cap, cap + 1, 1, 2), -1);
        assert_eq!(request(1, cap, cap, cap, 1, 1, 2), ROLLOVER | 65536);
        assert_eq!(request(4, 0, 0, 0, 1, -1, 0), ROLLOVER | cap);
        assert_eq!(request(4, 0, 0, 0, 1, -2, 0), -2);
        assert_eq!(request(1, 1, 0, 0, 1, 1, 2), -2);
        assert_eq!(permits(1, 1, 1, 1, cap), 1);
        assert_eq!(permits(1, 1, 1, 0, cap + 1), 0);
        assert_eq!(permits(1, 1, 1, 2, 1), 0);
        assert_eq!(permits(1, 4, 1, 1, 1), 0);
        assert_eq!(permits(1, 1, -1, 1, 1), -2);
        assert_eq!(permits(1, 1, 1, 100000001, 1), -2);
        assert_eq!(permits(6, 1, 1, 1, 1), -2);
    }

    #[test]
    fn distinguishes_errors_from_refusal() {
        assert_eq!(admit(0, 0, 0, 0, 1), -1);
        assert_eq!(admit(1, 0, 0, 0, 1), 65536);
        assert_eq!(admit(4, 0, 0, 0, 1), 8388608);
        assert_eq!(admit(1, 0, 0, 0, 8388609), -1);
        assert_eq!(admit(5, 0, 0, 0, 1), -2);
        assert_eq!(admit(3, -1, 0, 0, 1), -2);
    }
}
