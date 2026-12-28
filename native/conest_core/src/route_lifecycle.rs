//! Attachment route timers. One attempt is a whole outstanding window,
//! not each block still in flight when that window stalls.

#[derive(Clone, Copy, Debug)]
pub enum Retry {
    /// Also used by the sender as a lower bound for its stall timeout.
    Window {
        block_bytes: u32,
        slots: u32,
        bytes_per_second: f64,
    },
    /// The offer could not be handed over on any route.
    Reconnect,
    /// Other routes may carry blocks while this one cools down.
    Route,
}

/// Delay in milliseconds. `previous` counts prior retries, starting at zero.
/// The clock and the lifetime of the timer stay with the transfer owner.
pub fn retry_ms(kind: Retry, previous: u32) -> Option<u32> {
    let delay = match kind {
        Retry::Reconnect => [1, 2, 5, 10, 30, 60, 300][previous.min(6) as usize] * 1000,
        Retry::Route => (5000_u32 << previous.min(6)).min(300_000),
        Retry::Window {
            block_bytes,
            slots,
            bytes_per_second,
        } => {
            if block_bytes == 0 || slots == 0 {
                return None;
            }
            let floor = [30, 30, 60, 120, 300][previous.min(4) as usize] * 1000;
            // Until the first measurement allow a 1 Mbit/s path. Keep
            // two whole windows in the deadline to avoid resending healthy
            // blocks on a slow path. Round in deployed operation order.
            let rate = if bytes_per_second > 0.0 && bytes_per_second.is_finite() {
                bytes_per_second
            } else {
                128.0 * 1024.0
            };
            let bytes = u64::from(block_bytes) * u64::from(slots);
            let needed = (bytes as f64 * 2.0 / rate * 1000.0).round() as u32;
            needed.clamp(floor, 600_000)
        }
    };
    Some(delay)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn window(rate: f64) -> Retry {
        Retry::Window {
            block_bytes: 1024 * 1024,
            slots: 4,
            bytes_per_second: rate,
        }
    }

    #[test]
    fn adaptive_window_covers_the_slow_path_and_accepts_no_deadline_over_ten_minutes() {
        for rate in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            assert_eq!(retry_ms(window(rate), 0), Some(64_000));
        }
        assert_eq!(retry_ms(window(200.0 * 1024.0), 0), Some(40_960));
        assert_eq!(retry_ms(window(200.0 * 1024.0), 2), Some(60_000));
        assert_eq!(retry_ms(window(f64::MIN_POSITIVE), 0), Some(600_000));
        assert_eq!(retry_ms(window(f64::MAX), u32::MAX), Some(300_000));
        assert_eq!(
            retry_ms(
                Retry::Window {
                    block_bytes: u32::MAX,
                    slots: u32::MAX,
                    bytes_per_second: 1.0
                },
                0
            ),
            Some(600_000)
        );
    }

    #[test]
    fn independent_backoffs_saturate_without_wrapping() {
        for (i, (window_s, reconnect_s, route_s)) in [
            (30, 1, 5),
            (30, 2, 10),
            (60, 5, 20),
            (120, 10, 40),
            (300, 30, 80),
            (300, 60, 160),
            (300, 300, 300),
            (300, 300, 300),
        ]
        .into_iter()
        .enumerate()
        {
            let n = i as u32;
            assert_eq!(retry_ms(window(1e9), n), Some(window_s * 1000));
            assert_eq!(retry_ms(Retry::Reconnect, n), Some(reconnect_s * 1000));
            assert_eq!(retry_ms(Retry::Route, n), Some(route_s * 1000));
        }
        assert_eq!(retry_ms(Retry::Reconnect, u32::MAX), Some(300_000));
        assert_eq!(retry_ms(Retry::Route, u32::MAX), Some(300_000));
    }
}
