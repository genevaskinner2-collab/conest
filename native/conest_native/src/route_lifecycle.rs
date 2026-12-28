//! Stateless route deadline ABI. No timer ownership or transfer identity.

use conest_core::route_lifecycle::{Retry, retry_ms};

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
}
