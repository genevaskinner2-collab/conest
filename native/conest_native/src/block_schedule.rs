//! Value-only ABI for attachment source windows. No pointers, source
//! identities, object names, keys or file bytes cross this boundary.
use conest_core::block_schedule::{MAX_SOURCES, Source, refill};

/// One byte per route (load, then measured/resting/late/provider flags),
/// then three nibbles (count, window, provider limit). Up to 21 preferred
/// source ordinals, each plus one, packed least significant first. A full
/// four-peer window may need a second refill. Zero is full, -1 invalid.
#[unsafe(no_mangle)]
pub extern "C" fn conest_block_schedule_v1(flags: u64, a: f64, b: f64, c: f64, d: f64) -> i64 {
    let count = ((flags >> 32) & 15) as usize;
    let capacity = ((flags >> 36) & 15) as u8;
    let limit = ((flags >> 40) & 15) as u8;
    if flags >> 44 != 0 || !(1..=MAX_SOURCES).contains(&count) {
        return -1;
    }
    let mut sources = [Source::default(); MAX_SOURCES];
    for (index, rate) in [a, b, c, d].into_iter().enumerate() {
        let row = (flags >> (8 * index)) as u8;
        if index >= count {
            if row != 0 || rate != 0.0 {
                return -1;
            }
            continue;
        }
        sources[index] = Source {
            rate,
            load: row & 15,
            measured: row & 16 != 0,
            resting: row & 32 != 0,
            late: row & 64 != 0,
            provider: row & 128 != 0,
        };
    }
    let Some(window) = refill(&sources[..count], capacity, limit) else {
        return -1;
    };
    let mut packed = 0;
    for (i, &source) in window.picks().iter().take(21).enumerate() {
        packed |= (source as i64 + 1) << (3 * i);
    }
    packed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn boundaries_and_shared_provider_slots() {
        let header = (2 << 32) | (2 << 36) | (1 << 40);
        assert_eq!(
            conest_block_schedule_v1(header | 0x8080, 1.0, 1.0, 0.0, 0.0),
            1
        );
        assert_eq!(
            conest_block_schedule_v1(header | 0x8081, 1.0, 1.0, 0.0, 0.0),
            0
        );
        for invalid in [0, header | 1 << 44, header | 1 << 16, header | 0xf0f] {
            assert_eq!(conest_block_schedule_v1(invalid, 1.0, 1.0, 0.0, 0.0), -1);
        }
        let four = (4 << 32) | (8 << 36);
        let plan = conest_block_schedule_v1(four, 1.0, 1.0, 1.0, 1.0);
        for i in 0..21 {
            assert_eq!((plan >> (i * 3)) & 7, (i % 4) + 1);
        }
    }
}
