//! Settings clocks use scalar milliseconds. The two bundle instants in
//! the merge call use microseconds. Only -1 denotes a missing stamp.
use conest_core::settings::Fields;

fn fields(stamps: [i64; 3]) -> Fields {
    Fields {
        stamps: stamps.map(|value| (value != -1).then_some(value)),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_settings_next_v1(
    now: i64,
    bundle: i64,
    downloads: i64,
    reserve: i64,
    limit: i64,
) -> i64 {
    fields([downloads, reserve, limit])
        .next_ms(now, (bundle != -1).then_some(bundle))
        .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_settings_merge_v1(
    offered_us: i64,
    bundle_us: i64,
    downloads: i64,
    reserve: i64,
    limit: i64,
    later_id: i64,
) -> i64 {
    let Ok(later_id) = u8::try_from(later_id) else {
        return -1;
    };
    fields([downloads, reserve, limit])
        .winning_mask(offered_us, (bundle_us != -1).then_some(bundle_us), later_id)
        .map_or(-1, i64::from)
}

#[cfg(test)]
mod tests {
    use super::{conest_settings_merge_v1 as merge, conest_settings_next_v1 as next};

    #[test]
    fn sentinel_is_distinct_from_epoch_and_invalid_time() {
        assert_eq!(next(0, -1, -1, -1, -1), 0);
        assert_eq!(next(0, -1, 0, -1, -1), 1);
        assert_eq!(next(0, -2, 0, -1, -1), -1);
        assert_eq!(next(0, -1, 0, -2, -1), -1);
        assert_eq!(next(0, -1, 0, -1, i64::MAX), -1);
        assert_eq!(merge(0, -1, -1, 0, 0, 4), 5);
        assert_eq!(merge(0, 0, -1, 0, 0, 4), 4);
        assert_eq!(merge(0, -2, -1, 0, 0, 4), -1);
        assert_eq!(merge(0, 0, -1, 0, 0, 256), -1);
    }
}
