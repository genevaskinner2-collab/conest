//! Route deadline ABI. No timer ownership or transfer identity.

use conest_core::route_lifecycle::{Retry, RouteSamples, retry_ms};

/// Zero means invalid input. All valid deadlines are in 1,000..=600,000 ms.
#[unsafe(no_mangle)]
pub extern "C" fn conest_route_retry_ms_v1(
    kind: u32,
    previous: u32,
    block_bytes: u32,
    slots: u32,
    bytes_per_second: f64,
) -> u32 {
    let policy = match kind {
        0 => Retry::Window {
            block_bytes,
            slots,
            bytes_per_second,
        },
        1 => Retry::Reconnect,
        2 => Retry::Route,
        _ => return 0,
    };
    retry_ms(policy, previous).unwrap_or_default()
}

/// Observe a verified block and return this route's hedge delay in
/// microseconds. Zero rejects a bad duration or incompatible state.
///
/// # Safety
/// For a non-null aligned pointer with the expected size, the caller
/// supplies 35 exclusively borrowed i64 words, zeroed on first use and
/// subsequently modified only here. No pointer is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_route_sample_us_v1(
    window: *mut RouteSamples,
    words: u32,
    elapsed_us: i64,
) -> i64 {
    const _: () = assert!(size_of::<RouteSamples>() == 35 * size_of::<i64>());
    if window.is_null() || !window.is_aligned() || words != 35 {
        return 0;
    }
    unsafe { &mut *window }
        .record_us(elapsed_us)
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zero_is_never_an_immediate_timer() {
        for (kind, bytes, slots) in [(0, 0, 4), (0, 1, 0), (3, 0, 0)] {
            assert_eq!(conest_route_retry_ms_v1(kind, 0, bytes, slots, 0.0), 0);
        }
        assert_eq!(conest_route_retry_ms_v1(0, 0, 1 << 20, 4, 0.0), 64_000);
        assert_eq!(conest_route_retry_ms_v1(1, 0, 0, 0, 0.0), 1000);
        assert_eq!(conest_route_retry_ms_v1(2, 0, 0, 0, 0.0), 5000);
    }

    #[test]
    fn independent_windows_reject_invalid_updates() {
        let mut first = RouteSamples::default();
        let mut second = RouteSamples::default();
        let sample =
            |state, words, elapsed| unsafe { conest_route_sample_us_v1(state, words, elapsed) };
        assert_eq!(sample(std::ptr::null_mut(), 35, 1), 0);
        assert_eq!(sample(&mut first, 34, 7_000_000), 0);
        assert_eq!(sample(&mut first, 36, 7_000_000), 0);
        assert_eq!(sample(&mut first, 35, 0), 0);
        assert_eq!(sample(&mut first, 35, 1), 3_000_000);
        assert_eq!(sample(&mut second, 35, 1_500_001), 3_000_002);
        assert_eq!(sample(&mut first, 35, 9_000_000), 18_000_000);
        assert_eq!(sample(&mut second, 35, -1), 0);
        assert_eq!(sample(&mut second, 35, 1), 3_000_002);
    }
}
