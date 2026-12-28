//! One leaf call covers eight rows. No allocations, pointers or retained
//! handles. Each input is [10 elapsed seconds | 6 attempts | 40 age us].
//! All ones within an optional field denotes None. -1 pads a short batch.
use conest_core::forwarding::{Action, Pending};

#[unsafe(no_mangle)]
pub extern "C" fn conest_forward_batch_v1(
    a: i64,
    b: i64,
    c: i64,
    d: i64,
    e: i64,
    f: i64,
    g: i64,
    h: i64,
) -> i64 {
    const AGE_MASK: i64 = (1 << 40) - 1;
    let mut result = 0;
    let mut padded = false;
    for (index, row) in [a, b, c, d, e, f, g, h].into_iter().enumerate() {
        if row == -1 {
            padded = true;
            continue;
        }
        if padded || row >> 56 != 0 {
            return -1;
        }
        let age = row & AGE_MASK;
        let elapsed = row >> 46;
        let pending = Pending {
            age_us: (age != AGE_MASK).then_some(age as u64),
            attempts: ((row >> 40) & 63) as u8,
            since_attempt_secs: (elapsed != 1023).then_some(elapsed as u16),
        };
        let code = match pending.action() {
            Action::Hold => 0,
            Action::Try => 1,
            Action::Expire => 2,
        };
        result |= code << (2 * index);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::conest_forward_batch_v1 as batch;

    #[test]
    fn one_action_per_row_with_exact_boundaries() {
        let first = 1023 << 46;
        let late = 604_800_000_001;
        let future = (1 << 40) - 1;
        let due = (30 << 46) | (1 << 40);
        let wait = (29 << 46) | (1 << 40);
        assert_eq!(
            batch(first, late, future, due, wait, 0, first, late),
            0x9049
        );
        assert_eq!(batch(first, late, -1, -1, -1, -1, -1, -1), 9);
        assert_eq!(batch(-1, late, -1, -1, -1, -1, -1, -1), -1);
        assert_eq!(batch(1 << 56, 0, 0, 0, 0, 0, 0, 0), -1);
        assert_eq!(batch(-2, 0, 0, 0, 0, 0, 0, 0), -1);
    }
}
