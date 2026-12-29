/// Profile changes, refusals and owned groups have independent limits. A
/// withdrawn address keeps its retry obligation across a newer cosmetic
/// change until sharing is enabled again.
pub fn profile_batch(flags: u8, pending: u32, active: u8) -> Option<u8> {
    let capacity: u8 = match flags & 3 {
        0 => 4,
        1 => 2,
        2 => 1,
        _ => return None,
    };
    if flags > 31 || active > capacity {
        return None;
    }
    let starts = pending.min(u32::from(capacity - active)) as u8;
    let withdraw = flags & 3 == 0 && flags & 12 != 0 && flags & 16 == 0;
    Some(starts | (u8::from(withdraw) << 3))
}

const PROFILE_MINUTE_US: i64 = 60_000_000;
pub const MAX_GROUP_PROFILE: i64 = 1 << 40;

/// The lower three bits select live attempts from the last minute. The
/// remaining bits are the remaining wait in microseconds. Exclude samples
/// from a future local clock, including after a backward clock adjustment.
pub fn profile_window(flags: u8, revision: i64, ages: [i64; 3]) -> Option<i32> {
    if flags > 7 || flags & 1 == 0 || flags & 6 == 0 || !(0..MAX_GROUP_PROFILE).contains(&revision)
    {
        return None;
    }
    let mut keep = 0;
    let mut oldest = 0;
    for (ordinal, age) in ages.into_iter().enumerate() {
        if (0..PROFILE_MINUTE_US).contains(&age) {
            keep |= 1 << ordinal;
            oldest = oldest.max(age);
        }
    }
    if keep == 7 {
        keep |= ((PROFILE_MINUTE_US - oldest) as i32) << 3;
    }
    Some(keep)
}

#[test]
fn profile_fanout_is_bounded_and_withdrawals_survive_coalescing() {
    assert_eq!(profile_batch(0, u32::MAX, 1), Some(3));
    assert_eq!(profile_batch(1, 3, 0), Some(2));
    assert_eq!(profile_batch(2, 10, 0), Some(1));
    assert_eq!(profile_batch(3, 2, 0), None);
    assert_eq!(profile_batch(4, 1, 0), Some(9));
    assert_eq!(profile_batch(8, 3, 4), Some(8));
    assert_eq!(profile_batch(24, 3, 4), Some(0));
    assert_eq!(profile_batch(1, 1, 3), None);
    assert_eq!(profile_batch(32, 1, 3), None);
}

#[test]
fn profile_window_never_crosses_an_owner_or_overflows_a_revision() {
    assert_eq!(profile_window(6, 100, [0; 3]), None);
    assert_eq!(profile_window(1, 100, [0; 3]), None);
    assert_eq!(profile_window(3, MAX_GROUP_PROFILE, [0; 3]), None);
    assert_eq!(profile_window(3, -1, [0; 3]), None);
    assert_eq!(profile_window(3, MAX_GROUP_PROFILE - 1, [-1; 3]), Some(0));
    assert_eq!(profile_window(5, 0, [0, -1, 1]), Some(5));
    assert_eq!(profile_window(3, 5, [i64::MAX, 60_000_000, 1]), Some(4));
    assert_eq!(profile_window(3, 5, [0, 0, 59_999_999]), Some(15));
    assert_eq!(profile_window(3, 5, [0; 3]), Some(480_000_007));
}
