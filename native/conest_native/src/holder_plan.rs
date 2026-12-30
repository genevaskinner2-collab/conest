//! The whole signed sibling set fits in one pointer-free leaf call. Two
//! 31-bit rows per argument, with zero padding for unused slots. Masks use
//! the stable order XMPP, Matrix, email. No account data crosses the ABI.
use conest_core::holder_plan::{Candidate, MAX_HOLDERS, plan};

fn unpack(row: u32) -> Option<Candidate> {
    if row >> 31 != 0 {
        return None;
    }
    let mask = |offset: u32| ((row >> offset) & 7) as u8;
    let age = (row >> 21) as u16;
    Some(Candidate {
        reachable: mask(0),
        policy: mask(3),
        enabled: mask(6),
        relay: mask(9),
        busy: mask(12),
        other_route: row & (1 << 15) != 0,
        failing: row & (1 << 16) != 0,
        gateway_rank: ((row >> 17) & 15) as u8,
        heard_ago_seconds: (age != 1023).then_some(age),
    })
}

/// Returns a 3-bit carrier subset per row, then a one-based preferred
/// ordinal (zero when absent). A malformed row invalidates the batch.
#[unsafe(no_mangle)]
pub extern "C" fn conest_holder_plan_v1(
    a: i64,
    b: i64,
    c: i64,
    d: i64,
    e: i64,
    f: i64,
    g: i64,
    h: i64,
) -> i64 {
    let mut rows = [Candidate::default(); MAX_HOLDERS];
    let (pairs, _) = rows.as_chunks_mut::<2>();
    for (pair, word) in pairs.iter_mut().zip([a, b, c, d, e, f, g, h]) {
        let Some(low) = unpack(word as u32) else {
            return -1;
        };
        let Some(high) = unpack((word >> 32) as u32) else {
            return -1;
        };
        *pair = [low, high];
    }
    let Some(result) = plan(&rows) else { return -1 };
    let mut bits = (result.first.map_or(0, |index| index as i64 + 1)) << 48;
    for (index, admitted) in result.carriers.iter().enumerate() {
        bits |= i64::from(*admitted) << (3 * index);
    }
    bits
}

#[cfg(test)]
mod tests {
    use super::conest_holder_plan_v1 as select;

    #[test]
    fn exact_slot_offsets_rank_and_mask_order() {
        let relay = 7 | (3 << 3) | (5 << 6) | (1 << 9);
        let fresh = (1 << 15) | (900 << 21);
        let busy = relay | (1 << 12) | (1023 << 21);
        assert_eq!(select(0, 0, 0, 0, 0, 0, 0, 0), 0);
        assert_eq!(
            select(fresh, 0, 0, 0, 0, 0, 0, relay << 32),
            (16 << 48) | (1 << 45),
        );
        assert_eq!(
            select(busy | (fresh << 32), 0, 0, 0, 0, 0, 0, 0),
            (2 << 48) | 1,
        );
        assert_eq!(select(863, 0, 0, 0, 0, 0, 0, 0), (1 << 48) | 1);
    }

    #[test]
    fn busy_only_probe_keeps_carriers_but_yields_the_first_attempt() {
        let busy = 7 | (7 << 3) | (7 << 6) | (7 << 9) | (7 << 12);
        assert_eq!(select(busy, 0, 0, 0, 0, 0, 0, 0), 7);
        assert_eq!(select(busy | (1 << 15), 0, 0, 0, 0, 0, 0, 0), (1 << 48) | 7);
    }

    #[test]
    fn high_bits_and_preferences_outside_approved_mask_are_invalid() {
        for malformed in [1 << 31, i64::MIN, 1 << 9, -1] {
            assert_eq!(select(0, malformed, 0, 0, 0, 0, 0, 0), -1);
        }
    }
}
