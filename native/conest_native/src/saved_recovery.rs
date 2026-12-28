use conest_core::saved_recovery::{Evidence, Recovery, Replicas};

/// Ten 3-bit slots, least significant first. Each replica, then the
/// independent floor, uses live/tmp/rollback. The vault occupies slot 9.
#[unsafe(no_mangle)]
pub extern "C" fn conest_saved_recovery_v1(mut slots: u32) -> i32 {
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
    match disk.resolve() {
        Recovery::Lock => 0,
        Recovery::Absent => 1,
        Recovery::Migrate => 2,
        Recovery::Intact => 3,
        Recovery::RepairMirrorFirst => 4,
        Recovery::RepairPrimaryFirst => 5,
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
