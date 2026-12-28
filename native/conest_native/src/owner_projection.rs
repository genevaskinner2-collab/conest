use conest_core::owner_projection::{AccountProjection, Candidate, LIMIT, Refusal};

const HEADER: usize = 5;

fn plan(input: &[i64]) -> Option<i64> {
    let flags = input[3];
    if !(0..=7).contains(&flags) {
        return None;
    }
    let group = AccountProjection {
        group_size: input[0].try_into().ok()?,
        account_size: input[1].try_into().ok()?,
        owner: input[2].try_into().ok()?,
        privileged: flags & 1 != 0,
        newer_list: flags & 2 != 0,
        new_revocations: flags & 4 != 0,
        now_us: input[4],
    };
    let mut candidates = [Candidate::default(); LIMIT];
    let rows = &input[HEADER..];
    for (row, candidate) in rows.chunks_exact(2).zip(&mut candidates) {
        candidate.existing = row[0].try_into().ok()?;
        candidate.first_seen_us = (row[1] != i64::MIN).then_some(row[1]);
    }
    match group.plan(&candidates[..rows.len() / 2]) {
        Ok(change) => Some(
            i64::from(change.removed)
                | (i64::from(change.added) << 16)
                | (change.wake.map_or(0, |i| i64::from(i) + 1) << 32)
                | (i64::from(change.pin) << 37),
        ),
        Err(Refusal::OwnerLost) => Some(-2),
        Err(Refusal::Invalid) => None,
    }
}

/// One verified account. Header: group size, account size, owner bit,
/// flags, UTC microseconds. Rows: old bit and first-seen UTC microseconds
/// (i64::MIN if unknown). Returns remove and add masks, one-based wake
/// position and pin flag. -1 denotes malformed input, -2 a lost owner.
///
/// # Safety
/// The caller lends `words` aligned, initialized i64 values for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_owner_projection_v1(input: *const i64, words: usize) -> i64 {
    if input.is_null()
        || !input.is_aligned()
        || !(HEADER..=HEADER + 2 * LIMIT).contains(&words)
        || (words - HEADER) % 2 != 0
    {
        return -1;
    }
    // SAFETY: the length is bounded above and the slice never escapes.
    plan(unsafe { std::slice::from_raw_parts(input, words) }).unwrap_or(-1)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(words: &[i64]) -> i64 {
        // SAFETY: the slice stays readable and unchanged during the call.
        unsafe { conest_group_owner_projection_v1(words.as_ptr(), words.len()) }
    }

    #[test]
    fn owner_loss_is_distinct_from_invalid_command_and_no_change() {
        assert_eq!(call(&[1, 1, 1, 1, 0]), -2);
        assert_eq!(call(&[1, 1, 1, 1, 0, 1, i64::MIN]), 0);
        assert_eq!(call(&[1, 1, 1, 1, 0, 1, 0, 0, 0]), 2 << 32);
        assert_eq!(call(&[1, 1, 1, 9, 0]), -1);
        assert_eq!(call(&[1, 1, 1, 1, 0, 1, 0, 1, 0]), -1);
        assert_eq!(call(&[1, 1, 1, 1, 0, -1, 0]), -1);
        assert_eq!(call(&[1, 1, 1, 1, 0, 2, 0]), -1);
        assert_eq!(call(&[1, 1, 1, 1, 0, 1]), -1);
        assert_eq!(call(&[17, 0, 0, 0, 0]), -1);
        assert_eq!(call(&[0; 39]), -1);
        assert_eq!(call(&[]), -1);
    }

    #[test]
    fn all_sixteen_positions_survive_the_round_trip() {
        let mut words = vec![16, 16, 1, 1, 86_400_000_000];
        for i in 0..15 {
            words.extend_from_slice(&[1 << i, i64::MIN]);
        }
        words.extend_from_slice(&[0, 0]);
        assert_eq!(call(&words), (1 << 37) | (1 << 31) | (1 << 15));
        words[36] = 1;
        assert_eq!(call(&words), (1 << 37) | (16 << 32) | (1 << 15));
    }
}
