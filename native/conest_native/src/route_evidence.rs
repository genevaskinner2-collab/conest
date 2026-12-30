use conest_core::route_evidence::RouteEvidence;

#[unsafe(no_mangle)]
pub extern "C" fn conest_route_evidence_new_v1() -> *mut RouteEvidence {
    Box::into_raw(Box::default())
}

/// # Safety
/// A non-null pointer is exclusively owned, returned by new_v1 and freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_route_evidence_free_v1(state: *mut RouteEvidence) {
    if !state.is_null() {
        drop(unsafe { Box::from_raw(state) });
    }
}

fn output<'a>(rows: impl Iterator<Item = &'a [u16]>, dst: &mut [u16]) -> i32 {
    let mut at = 0;
    for key in rows {
        let end = at + 1 + key.len();
        if end > dst.len() {
            return -1;
        }
        dst[at] = key.len() as u16;
        dst[at + 1..end].copy_from_slice(key);
        at = end;
    }
    at as i32
}

/// # Safety
/// State is one live, exclusively borrowed profile handle. Frame is a
/// disjoint, aligned array of len initialized u16s for this synchronous
/// call. Input is three lengths then peer, delivery key and route. Query
/// results overwrite it with length-prefixed route IDs. No pointer escapes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_route_evidence_v1(
    state: *mut RouteEvidence,
    operation: u8,
    now: i64,
    families: u32,
    frame: *mut u16,
    len: usize,
) -> i32 {
    if operation > 11 {
        return -1;
    }
    unsafe { conest_route_evidence_v2(state, operation, now, families, frame, len) }
}

/// # Safety
/// Same ownership and frame rules as v1. Operations 12..=17 add per-peer
/// probe registration, matching, completion and reply/request budgets.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_route_evidence_v2(
    state: *mut RouteEvidence,
    operation: u8,
    now: i64,
    families: u32,
    frame: *mut u16,
    len: usize,
) -> i32 {
    if state.is_null()
        || !state.is_aligned()
        || frame.is_null()
        || !frame.is_aligned()
        || !(3..=65600).contains(&len)
    {
        return -1;
    }
    let table = unsafe { &mut *state };
    let words = unsafe { std::slice::from_raw_parts_mut(frame, len) };
    let (a, b, c) = (words[0] as usize, words[1] as usize, words[2] as usize);
    if a > 1024 || b > 4096 || c > 1024 || 3 + a + b + c > len {
        return -1;
    }
    let peer = &words[3..3 + a];
    let id = &words[3 + a..3 + a + b];
    let route = &words[3 + a + b..3 + a + b + c];
    match operation {
        0 => *table = RouteEvidence::default(),
        1 => return table.confirmed_count() as i32,
        2 if b != 0 => return i32::from(table.confirmed(id)),
        3 if b != 0 => return i32::from(table.handed_off(id)),
        4 if b != 0 && c != 0 => table.stored(id, route, now),
        5 if a != 0 && b != 0 && c != 0 && families.count_ones() <= 1 => {
            table.sent(peer, id, route, families, now)
        }
        6 if a != 0 && b != 0 => table.confirm(peer, id, families),
        7 | 8 if a != 0 && c != 0 => table.probe(peer, route, now, operation == 7),
        9 | 10 if b != 0 => {
            let stores = table.stores(id, (operation == 10).then_some(now));
            return output(stores, words);
        }
        11 if a != 0 => {
            let pending = table.suspects(peer, now);
            return output(pending, words);
        }
        12 if a != 0 && b != 0 => return i32::from(table.start_probe(peer, id)),
        13 if a != 0 && b != 0 => return i32::from(table.matches_probe(peer, id)),
        14 if a != 0 && b != 0 => return i32::from(table.finish_probe(peer, id)),
        15 | 16 if a != 0 => return i32::from(table.admit_reply(peer, now, operation == 16)),
        17 if a != 0 => return table.capabilities(peer, now),
        _ => return -1,
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounded_opaque_keys_and_independent_handles() {
        let one = conest_route_evidence_new_v1();
        let other = conest_route_evidence_new_v1();
        let invoke = |table, op, data: &mut [u16]| unsafe {
            conest_route_evidence_v1(table, op, 0, 0, data.as_mut_ptr(), data.len())
        };
        let mut frame = [1, 2, 2, 1, 1, 2, 0xd801, 0];
        assert_eq!(invoke(one, 4, &mut frame), 0);
        assert_eq!(invoke(other, 9, &mut frame), 0);
        assert_eq!(invoke(one, 9, &mut frame), 3);
        assert_eq!(&frame[..3], &[2, 0xd801, 0]);
        assert_eq!(invoke(one, 5, &mut frame), -1);
        assert_eq!(invoke(other, 9, &mut [0, 1, 0]), -1);
        unsafe {
            conest_route_evidence_free_v1(one);
            conest_route_evidence_free_v1(other);
        }
    }
}
