use conest_core::quota::{Traffic, Usage};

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
    let traffic = match class {
        0 => Traffic::Held,
        1 => Traffic::MeteredHistory,
        2 => Traffic::SteadyHistory,
        3 => Traffic::FastHistory,
        4 => Traffic::File,
        _ => return -2,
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
    fn distinguishes_errors_from_refusal() {
        assert_eq!(admit(0, 0, 0, 0, 1), -1);
        assert_eq!(admit(1, 0, 0, 0, 1), 65536);
        assert_eq!(admit(4, 0, 0, 0, 1), 8388608);
        assert_eq!(admit(1, 0, 0, 0, 8388609), -1);
        assert_eq!(admit(5, 0, 0, 0, 1), -2);
        assert_eq!(admit(3, -1, 0, 0, 1), -2);
    }
}
