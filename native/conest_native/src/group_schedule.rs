//! Bounded group scheduling snapshot. No device identities or file data.
use conest_core::group_schedule::{MAX_PROVIDERS, Pieces, Provider, WORDS, reserve};

const STRIDE: usize = WORDS + 2;
const MAX_WORDS: usize = WORDS + STRIDE * MAX_PROVIDERS;

fn plan(snapshot: &[u64], pieces: u32, slots: u32) -> Option<i64> {
    let (taken, rows) = snapshot.split_at(WORDS);
    if rows.len() % STRIDE != 0 {
        return None;
    }
    let mut providers = [Provider::default(); MAX_PROVIDERS];
    for (provider, row) in providers.iter_mut().zip(rows.chunks_exact(STRIDE)) {
        provider.bytes_per_second = f64::from_bits(row[0]);
        provider.in_flight = u8::try_from(row[1]).ok()?;
        provider.available = Pieces(row[2..].try_into().ok()?);
    }
    let window = reserve(
        pieces as usize,
        slots as usize,
        Pieces(taken.try_into().ok()?),
        &providers[..rows.len() / STRIDE],
    )?;
    let mut encoded = 0;
    for (i, pick) in window.entries().iter().enumerate() {
        let item = 0x4000 | ((pick.provider as i64) << 9) | (pick.piece as i64);
        encoded |= item << (15 * i);
    }
    Some(encoded)
}

/// Eight occupied-range words followed by one speed, one load and eight
/// availability words per peer. Up to four 15-bit picks, or -1 on error.
///
/// # Safety
/// `snapshot` references `words` initialized, aligned u64 values that remain
/// readable and unchanged during this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_schedule_v1(
    snapshot: *const u64,
    words: usize,
    pieces: u32,
    slots: u32,
) -> i64 {
    if snapshot.is_null() || !snapshot.is_aligned() || !(WORDS..=MAX_WORDS).contains(&words) {
        return -1;
    }
    // SAFETY: the caller supplies the initialized words; lengths are bounded
    // above and the slice never escapes this function.
    let input = unsafe { std::slice::from_raw_parts(snapshot, words) };
    plan(input, pieces, slots).unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dispatch(input: &[u64]) -> i64 {
        // SAFETY: the slice is alive and immutable throughout the call.
        unsafe { conest_group_schedule_v1(input.as_ptr(), input.len(), 512, 4) }
    }

    #[test]
    fn packed_order_preserves_high_bits_and_padding() {
        let mut input = [0u64; WORDS + 2 * STRIDE];
        input[WORDS] = 1f64.to_bits();
        input[WORDS + 2] = 7;
        input[WORDS + STRIDE] = 1f64.to_bits();
        input[WORDS + STRIDE + 2] = 7;
        input[WORDS + 2 * STRIDE - 1] = 1u64 << 63;
        assert_eq!(
            dispatch(&input),
            0x43ff | (0x4000 << 15) | (0x4001 << 30) | (0x4202 << 45)
        );
        input[0] = 7;
        assert_eq!(dispatch(&input), 0x43ff);
        input[7] = 1u64 << 63;
        assert_eq!(dispatch(&input), 0);
    }

    #[test]
    fn invalid_lengths_load_and_rate_return_a_sentinel() {
        for len in [0, WORDS - 1, WORDS + 1, MAX_WORDS + 1] {
            assert_eq!(dispatch(&vec![0; len]), -1);
        }
        let mut input = [0u64; WORDS + STRIDE];
        assert_eq!(dispatch(&input), -1);
        input[WORDS] = 1f64.to_bits();
        input[WORDS + 1] = u64::MAX;
        assert_eq!(dispatch(&input), -1);
    }
}
