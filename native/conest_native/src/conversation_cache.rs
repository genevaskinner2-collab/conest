use conest_core::conversation_cache::{LIMIT, candidates};

/// # Safety
/// The caller lends a writable, aligned array of references + files rows
/// of four i64 values each. No pointers survive the call. On success the
/// first word is the total bytes in use. Words 1 and 2 of each returned
/// row are the original observed file ordinal and last access time.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_cache_candidates_v1(
    rows: *mut [i64; 4],
    references: u32,
    files: u32,
    unclaimed: i64,
) -> i32 {
    if rows.is_null()
        || !rows.is_aligned()
        || files == 0
        || u64::from(references) + u64::from(files) > LIMIT as u64
    {
        return -1;
    }
    let rows = unsafe { std::slice::from_raw_parts_mut(rows, (references + files) as usize) };
    let (claims, observed) = rows.split_at(references as usize);
    let Some(plan) = candidates(claims, observed, unclaimed) else {
        return -1;
    };
    rows[0][0] = plan.used;
    let count = plan.oldest.len() as i32;
    for (row, (index, access)) in rows.iter_mut().zip(plan.oldest) {
        row[1] = index as i64;
        row[2] = access;
    }
    count
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_borrows_and_invalid_plans_leave_input_intact() {
        let mut rows = [[1, 2, -30, 0], [2, 7, 0, 0], [-1, 8, -31, 0]];
        let original = rows;
        let data = rows.as_mut_ptr();
        for (ptr, refs, files, bytes) in [
            (std::ptr::null_mut(), 0, 1, 0),
            (data.cast::<u8>().wrapping_add(1).cast(), 1, 2, 0),
            (data, 0, 0, 0),
            (data, u32::MAX, 1, 0),
            (data, 1, LIMIT as u32, 0),
            (data, 1, 2, i64::MAX),
        ] {
            assert_eq!(
                unsafe { conest_cache_candidates_v1(ptr, refs, files, bytes) },
                -1
            );
            assert_eq!(rows, original);
        }
        assert_eq!(unsafe { conest_cache_candidates_v1(data, 1, 2, 4) }, 2);
        assert_eq!(&rows[0][..3], &[19, 1, -31]);
        assert_eq!(&rows[1][1..3], &[0, -30]);
    }
}
