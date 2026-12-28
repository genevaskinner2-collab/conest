use conest_core::departure::{Grant, Transition};

const WIDTH: usize = 8;
const LIMIT: usize = 1024;

/// One batch for a single grant. Each row contains the parent count, five
/// parent masks, checkpoint flags and a zeroed slot for the selection bit.
/// Flags on the batch identify a sibling and suspension, respectively.
/// Returns 0 to check every selected cutoff, 1 to check a provisional
/// cutoff, 2 to deny, or -1 on invalid input (discard all output).
///
/// # Safety
/// The caller lends exclusive access to `words` initialized, aligned u16
/// values for this call. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_departure_v1(
    input: *mut u16,
    words: usize,
    flags: u8,
) -> i32 {
    if input.is_null()
        || !input.is_aligned()
        || !(WIDTH..=WIDTH * LIMIT).contains(&words)
        || !words.is_multiple_of(WIDTH)
        || flags > 3
    {
        return -1;
    }
    // SAFETY: bounded above and exclusively borrowed for this call.
    let rows = unsafe { std::slice::from_raw_parts_mut(input, words) };
    let mut grant = Grant::new(flags & 1 != 0, flags & 2 != 0);
    for row in rows.chunks_exact_mut(WIDTH) {
        if row[6] > 7 || row[7] != 0 {
            return -1;
        }
        let Ok(selected) = grant.include(Transition {
            parents: row[0],
            eligible: row[1],
            pinned: row[2],
            projected: row[3],
            automatic: row[4],
            left: row[5],
            direct: row[6] & 1 != 0,
            repaired: row[6] & 2 != 0,
            revoked: row[6] & 4 != 0,
        }) else {
            return -1;
        };
        row[7] = u16::from(selected);
    }
    grant.finish() as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(words: &mut [u16], flags: u8) -> i32 {
        // SAFETY: Exclusive slice specifies the exact initialized word count.
        unsafe { conest_group_departure_v1(words.as_mut_ptr(), words.len(), flags) }
    }

    #[test]
    fn malformed_commands_fail_closed() {
        assert_eq!(call(&mut [], 0), -1);
        assert_eq!(call(&mut [0; WIDTH - 1], 0), -1);
        assert_eq!(call(&mut [0; WIDTH + 1], 0), -1);
        assert_eq!(call(&mut [0; WIDTH * (LIMIT + 1)], 0), -1);
        assert_eq!(call(&mut [1, 1, 1, 1, 0, 0, 1, 0], 4), -1);
        assert_eq!(call(&mut [1, 1, 1, 1, 0, 0, 8, 0], 0), -1);
        assert_eq!(call(&mut [1, 1, 1, 1, 0, 0, 0, 1], 3), -1);
    }

    #[test]
    fn selects_only_cutoffs_on_the_requested_grant() {
        let mut rows = [1, 0, 1, 1, 0, 0, 1, 0, 2, 3, 2, 2, 1, 0, 2, 0];
        assert_eq!(call(&mut rows, 3), 0);
        assert_eq!((rows[7], rows[15]), (0, 1));
        rows[15] = 0;
        rows[14] = 4;
        assert_eq!(call(&mut rows, 3), 2);
        rows[9] = 1;
        assert_eq!(call(&mut rows, 3), 1);
    }
}
