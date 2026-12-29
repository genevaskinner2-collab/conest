use conest_core::saved_recovery::{Evidence, Recovery, Replicas};

/// Ten 3-bit slots, least significant first. Each replica, then the
/// independent floor, uses live/tmp/rollback. The vault occupies slot 9.
#[unsafe(no_mangle)]
pub extern "C" fn conest_saved_recovery_v1(slots: u32) -> i32 {
    recovery(slots, None)
}

/// The existing evidence layout plus bit 30 for a strictly older package.
#[unsafe(no_mangle)]
pub extern "C" fn conest_saved_supplement_v1(slots: u32) -> i32 {
    recovery(slots & !(1 << 30), Some(slots & (1 << 30) == 0))
}

fn recovery(mut slots: u32, supplement: Option<bool>) -> i32 {
    let mut disk = Replicas::default();
    for target in disk
        .primary
        .iter_mut()
        .chain(&mut disk.mirror)
        .chain(&mut disk.floor)
        .chain(std::iter::once(&mut disk.vault))
    {
        *target = match slots & 7 {
            0 => Evidence::Missing,
            1 => Evidence::Damaged,
            2 => Evidence::Legacy,
            3 => Evidence::Older,
            4 => Evidence::Current,
            _ => return -1,
        };
        slots >>= 3;
    }
    if slots != 0 {
        return -1;
    }
    let plan = match supplement {
        Some(current) => disk.with_supplement(current),
        None => disk.resolve(),
    };
    match plan {
        Recovery::Lock => 0,
        Recovery::Absent => 1,
        Recovery::Migrate => 2,
        Recovery::Intact => 3,
        Recovery::RepairMirrorFirst => 4,
        Recovery::RepairPrimaryFirst => 5,
        Recovery::VerifyLocalReceipt => 6,
    }
}

#[test]
fn supplement_does_not_change_legacy_abi() {
    let check = conest_saved_supplement_v1;
    assert_eq!(check(0), 6);
    assert_eq!(check(3 << 27), 4);
    assert_eq!(check(3 << 27 | 1 << 30), 0);
    assert_eq!(check(4 << 12), 5);
    assert_eq!(check(4 << 12 | 1), 0);
    assert_eq!(check(1 << 31), -1);
    for i in 0..10 {
        assert_eq!(check(7 << (3 * i)), -1);
    }
}

#[cfg(test)]
mod tests {
    use super::conest_saved_recovery_v1 as plan;
    #[test]
    fn bounded_evidence_and_repair_order() {
        assert_eq!(plan(0), 1);
        assert_eq!(plan(2), 2);
        assert_eq!(plan(4 | 4 << 9 | 4 << 18), 3);
        assert_eq!(plan(4 | 4 << 3), 0);
        assert_eq!(plan(3 | 4 << 12), 5);
        assert_eq!(plan(4 | 4 << 27), 4);
        for i in 0..10 {
            assert_eq!(plan(5 << (3 * i)), -1);
        }
        assert_eq!(plan(1 << 30), -1);
    }
}

/// Bit order: fresh enrollment enabled, protected restore, vault present,
/// identity present, local evidence, pending creation, live lower bound.
#[unsafe(no_mangle)]
pub extern "C" fn conest_saved_creation_v1(flags: u32) -> i32 {
    use conest_core::saved_recovery::{Creation, creation};
    if flags >= 128 {
        return -1;
    }
    let f = |i: u32| flags & (1u32 << i) != 0;
    match creation(f(0), f(1), f(2), f(3), f(4), f(5), f(6)) {
        Creation::Lock => 0,
        Creation::Ordinary => 1,
        Creation::Eligible => 2,
        Creation::Resume => 3,
        Creation::CheckPublished => 4,
    }
}

#[test]
fn creation_never_enrolls_a_declared_restore() {
    let select = conest_saved_creation_v1;
    assert_eq!(select(1), 2);
    assert_eq!(select(5), 1);
    assert_eq!(select(33), 3);
    assert_eq!(select(35), 0);
    assert_eq!(select(60), 4);
    assert_eq!(select(128), -1);
}

/// Compare bounded metadata only. An invalid counter always fails closed.
#[unsafe(no_mangle)]
pub extern "C" fn conest_saved_revision_v1(
    generation: i64,
    count: i64,
    witness_generation: i64,
    witness_count: i64,
) -> i32 {
    use conest_core::saved_recovery::{Revision::*, compare_revision};
    match compare_revision(generation, count, witness_generation, witness_count) {
        Conflict => 0,
        Exact => 1,
        Prefix => 2,
        Ahead => 3,
    }
}

#[test]
fn revision_distinguishes_an_advance_from_a_matching_prefix() {
    let check = conest_saved_revision_v1;
    assert_eq!(check(0, 0, 2, 4), 3);
    assert_eq!(check(2, 4, 2, 4), 1);
    assert_eq!(check(2, 4, 2, 5), 0);
    assert_eq!(check(2, 4, 1, 0), 2);
    assert_eq!(check(3, 5, 1, 4), 0);
    assert_eq!(check(1, 0, 1 << 53, 2), 0);
    assert_eq!(check(2, 4, 3, 2049), 0);
}
