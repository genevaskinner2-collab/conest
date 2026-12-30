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

/// Predecessor -2 identifies a fresh ledger, -1 an existing ledger without
/// a retained day. Neither proves a handoff on clock reversal.
/// A date of -1 requests settlement after a refund. Other dates are UTC days.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_quota_day_v1(
    day: i64,
    predecessor: i64,
    today: i64,
    activity: i64,
) -> i64 {
    use conest_core::quota::{Activity, Baseline, Checkpoint, checkpoint};
    if !(0..=MAX_DAY).contains(&day)
        || !(-2..day).contains(&predecessor)
        || !(-1..=MAX_DAY).contains(&today)
    {
        return -2;
    }
    let traffic = match activity {
        0 => Activity::Empty,
        1 => Activity::Pending,
        2 => Activity::Funded,
        _ => return -2,
    };
    match checkpoint(
        day as u32,
        match predecessor {
            -2 => Baseline::Fresh,
            -1 => Baseline::Existing,
            _ => Baseline::Retained,
        },
        u32::try_from(today).ok(),
        traffic,
    ) {
        Checkpoint::Keep => 0,
        Checkpoint::Hold => 1,
        Checkpoint::Capture => 2,
        Checkpoint::Restore => 3,
    }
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

/// Non-consuming file request preview. Bits 0 and 1 mark a valid clock
/// and provisional totals. Bits 2 and 3 encode available/pending/full slots.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_quota_pull_v1(
    flags: i64,
    day: i64,
    now_ms: i64,
    shared: i64,
    bytes: i64,
) -> i64 {
    conest_sync_quota_pull_v2(flags, day, now_ms, shared, bytes, 0)
}

/// In-flight ranges count once per file index across all hedges. Bit 32
/// requests a wake at retirement, alongside the normal UTC deadline.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sync_quota_pull_v2(
    flags: i64,
    day: i64,
    now_ms: i64,
    shared: i64,
    bytes: i64,
    outstanding: i64,
) -> i64 {
    use conest_core::quota::{FilePull, PeerSlot};
    if !(0..12).contains(&flags)
        || !(-1..=MAX_DAY).contains(&day)
        || !(0..=MAX_DAY * 86_400_000).contains(&now_ms)
        || outstanding < 0
        || shared < 0
        || bytes <= 0
    {
        return -2;
    }
    let peer = match flags >> 2 {
        0 => PeerSlot::Available,
        1 => PeerSlot::Pending,
        _ => PeerSlot::Occupied,
    };
    FilePull {
        day: u32::try_from(day).ok(),
        shared: shared as u64,
        peer,
        clock_ready: flags & 1 != 0,
        settling: flags & 2 != 0,
    }
    .preview(bytes as u64, now_ms as u64, outstanding as u64)
    .map_or(-2, |wake| {
        wake.delay_ms as i64 | (i64::from(wake.on_release) << 32)
    })
}

#[test]
fn preview_counts_active_ranges_against_the_current_day() {
    use conest_sync_quota_pull_v2 as pull;
    let cap = 1 << 30;
    assert_eq!(pull(1, 0, 0, cap - 8, 4, 4), 0);
    assert_eq!(pull(1, 0, 0, cap - 8, 4, 5), (1 << 32) | 86_400_000);
    assert_eq!(pull(1, 0, 0, cap - 8, 9, 5), 86_400_000);
    assert_eq!(pull(1, 0, 86_400_000, cap, 1, cap - 1), 0);
    assert_eq!(pull(1, 0, 86_400_000, cap, 1, cap), (1 << 32) | 86_400_000);
    for invalid in [-1, cap + 1, i64::MAX] {
        assert_eq!(pull(1, 0, 0, 0, 1, invalid), -2);
    }
}

#[test]
fn file_preview_cannot_bypass_an_occupied_peer_table() {
    use conest_sync_quota_pull_v1 as pull;
    let cap = 1 << 30;
    assert_eq!(pull(1, 0, 0, cap - 1, 1), 0);
    assert_eq!(pull(1, 0, 0, cap, 1), 86_400_000);
    assert_eq!(pull(0, 0, 0, 0, 1), 86_400_000);
    assert_eq!(pull(3, 0, 0, cap, 1), 30_000);
    assert_eq!(pull(9, 0, 0, 0, 1), 86_400_000);
    assert_eq!(pull(5, 0, 0, 0, 1), 30_000);
    assert_eq!(pull(9, 0, 86_400_000, cap, 1), 0);
    for invalid in [-1, 12, i64::MAX] {
        assert_eq!(pull(invalid, 0, 0, 0, 1), -2);
    }
    assert_eq!(pull(1, -2, 0, 0, 1), -2);
    assert_eq!(pull(1, 0, -1, 0, 1), -2);
    assert_eq!(pull(1, 0, i64::MAX, 0, 1), -2);
    assert_eq!(pull(1, 0, 0, -1, 1), -2);
    assert_eq!(pull(1, 0, 0, cap + 1, 1), -2);
    assert_eq!(pull(1, 0, 0, 0, 0), -2);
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
    fn checkpoint_rejects_reversed_or_invalid_dates() {
        use super::conest_sync_quota_day_v1 as step;
        assert_eq!(step(0, -1, 1, 0), 2);
        assert_eq!(step(1, -2, 0, 0), 1);
        assert_eq!(step(1, -2, 2, 1), 0);
        assert_eq!(step(1, -2, 2, 2), 2);
        assert_eq!(step(1, 0, 0, 0), 1);
        assert_eq!(step(2, 0, 3, 1), 0);
        assert_eq!(step(2, 0, 3, 2), 2);
        assert_eq!(step(1, 0, -1, 0), 3);
        assert_eq!(step(1, 0, -1, 1), 0);
        for (day, prior, today, activity) in [
            (-1, -1, 1, 0),
            (1, 1, 2, 0),
            (1, 2, 2, 0),
            (1, -3, 2, 0),
            (1, -1, -2, 0),
            (100000001, 1, 2, 0),
            (1, 0, 100000001, 0),
            (1, 0, 2, 3),
            (1, 0, 2, -1),
        ] {
            assert_eq!(step(day, prior, today, activity), -2);
        }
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
