//! Recovery of one cumulative Saved deletion history. The vault owner
//! authenticates each record and verifies the prefix relation first.
//! No names, identifiers, keys or file handles enter this decision.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub enum Evidence {
    #[default]
    Missing,
    Damaged,
    Legacy,
    Older,
    Current,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Recovery {
    Lock,
    Absent,
    Migrate,
    Intact,
    RepairMirrorFirst,
    RepairPrimaryFirst,
    VerifyLocalReceipt,
}

/// Within each role the order is live file, flushed intent, rollback file.
#[derive(Default, Debug)]
pub struct Replicas {
    pub primary: [Evidence; 3],
    pub mirror: [Evidence; 3],
    pub floor: [Evidence; 3],
    pub vault: Evidence,
}

impl Replicas {
    /// A separately selected complete set has already been authenticated
    /// against its receipt, the profile and every available prefix. A stale
    /// package is only a lower bound. Never let it satisfy a missing role.
    pub fn with_supplement(&self, current: bool) -> Recovery {
        use Evidence::*;
        use Recovery::*;
        let mut local = false;
        for slot in self
            .primary
            .iter()
            .chain(&self.mirror)
            .chain(&self.floor)
            .chain([&self.vault])
        {
            match slot {
                Legacy | Damaged => return Lock,
                Current | Older => local = true,
                Missing => {}
            }
        }
        let ordinary = self.resolve();
        if !current || ordinary == Intact {
            return ordinary;
        }
        if !local {
            return VerifyLocalReceipt;
        }
        self.repair_order()
    }

    pub fn resolve(&self) -> Recovery {
        use Evidence::*;
        use Recovery::*;
        let Self {
            primary,
            mirror,
            floor,
            vault,
        } = self;
        if mirror.contains(&Legacy) || floor.contains(&Legacy) || matches!(vault, Legacy | Damaged)
        {
            return Lock;
        }

        let damaged =
            primary.contains(&Damaged) || mirror.contains(&Damaged) || floor.contains(&Damaged);
        let exact = *vault == Current || floor.contains(&Current);
        let has_primary = primary.contains(&Current);
        let has_mirror = mirror.contains(&Current);
        if !has_primary && !has_mirror {
            if damaged
                || *vault != Missing
                || *floor != [Missing; 3]
                || primary.contains(&Older)
                || mirror.contains(&Older)
            {
                return Lock;
            }
            return if primary.contains(&Legacy) {
                Migrate
            } else {
                Absent
            };
        }

        // Without an exact marker we need evidence from both replica
        // roles. An intent can lead its older intact peer by one or more
        // cumulative writes. Damage instead requires two current replicas.
        if !exact && !(has_primary && has_mirror) {
            let other = if has_primary { mirror } else { primary };
            if damaged || !(other.contains(&Older) || other.contains(&Legacy)) {
                return Lock;
            }
        }

        let clean = [Current, Missing, Missing];
        if *primary == clean && *mirror == clean && *floor == clean {
            return Intact;
        }
        self.repair_order()
    }

    fn repair_order(&self) -> Recovery {
        use Recovery::*;
        // Never overwrite the sole newer intent while repairing its peer.
        if self.mirror[1..].contains(&Evidence::Current) {
            RepairPrimaryFirst
        } else {
            RepairMirrorFirst
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Evidence::*, Recovery::*, *};

    #[test]
    fn only_a_matching_set_can_repair_a_missing_anchor() {
        let mut disk = Replicas::default();
        assert_eq!(disk.resolve(), Absent);
        disk.primary[0] = Legacy;
        assert_eq!(disk.resolve(), Migrate);
        disk.mirror[1] = Current;
        assert_eq!(disk.resolve(), RepairPrimaryFirst);
        disk.primary[0] = Older;
        assert_eq!(disk.resolve(), RepairPrimaryFirst);
        disk.primary[2] = Damaged;
        assert_eq!(disk.resolve(), Lock);
        disk.vault = Current;
        assert_eq!(disk.resolve(), RepairPrimaryFirst);
        disk.mirror[1] = Missing;
        assert_eq!(disk.resolve(), Lock);
    }

    #[test]
    fn complete_supplement_requires_independent_matching_local_evidence() {
        let mut disk = Replicas::default();
        assert_eq!(disk.with_supplement(true), VerifyLocalReceipt);
        disk.vault = Older;
        assert_eq!(disk.with_supplement(true), RepairMirrorFirst);
        assert_eq!(disk.with_supplement(false), Lock);
        disk.mirror[1] = Current;
        assert_eq!(disk.with_supplement(true), RepairPrimaryFirst);
        disk.primary[0] = Legacy;
        assert_eq!(disk.with_supplement(true), Lock);
        disk.primary[0] = Current;
        disk.floor[0] = Damaged;
        assert_eq!(disk.with_supplement(true), Lock);
        assert_eq!(disk.with_supplement(false), Lock);
    }

    #[test]
    fn siblings_are_never_independent_replicas() {
        for mask in 1..8 {
            let files = std::array::from_fn(|i| {
                if mask & (1 << i) != 0 {
                    Current
                } else {
                    Missing
                }
            });
            let mut disk = Replicas {
                primary: files,
                ..Default::default()
            };
            assert_eq!(disk.resolve(), Lock);
            disk.mirror = files;
            assert_ne!(disk.resolve(), Lock);
            disk.primary = [Missing; 3];
            assert_eq!(disk.resolve(), Lock);
        }
    }

    #[test]
    fn a_rewrite_may_drop_the_vault_marker_but_never_the_floor() {
        let clean = [Current, Missing, Missing];
        let mut disk = Replicas {
            primary: clean,
            mirror: clean,
            floor: clean,
            vault: Missing,
        };
        assert_eq!(disk.resolve(), Intact);
        disk.floor[0] = Damaged;
        assert_eq!(disk.resolve(), RepairMirrorFirst);
        disk.mirror[0] = Older;
        assert_eq!(disk.resolve(), Lock);
        disk.floor[0] = Current;
        assert_eq!(disk.resolve(), RepairMirrorFirst);
        disk.mirror[2] = Legacy;
        assert_eq!(disk.resolve(), Lock);
    }
}

/// A pending creation is not a general restore mechanism. Only a new
/// sandbox profile without an existing vault may enter enrollment. Both
/// recovery actions require authentication of the complete initial image.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Creation {
    Lock,
    Ordinary,
    Eligible,
    Resume,
    CheckPublished,
}

pub fn creation(
    sandbox: bool,
    protected: bool,
    has_vault: bool,
    identity: bool,
    evidence: bool,
    pending: bool,
    live: bool,
) -> Creation {
    use Creation::*;
    if pending {
        if has_vault {
            return if identity && evidence {
                CheckPublished
            } else {
                Lock
            };
        }
        return if sandbox && !protected && !identity && !live {
            Resume
        } else {
            Lock
        };
    }
    if identity {
        return Ordinary;
    }
    if protected || evidence || live {
        return Lock;
    }
    if sandbox && !has_vault {
        Eligible
    } else {
        Ordinary
    }
}

#[test]
fn fresh_creation_is_not_a_way_to_replace_an_enrolled_or_populated_vault() {
    use Creation::*;
    for flags in 0..128 {
        let f = |i| flags & (1 << i) != 0;
        let action = creation(f(0), f(1), f(2), f(3), f(4), f(5), f(6));
        match action {
            Eligible => assert_eq!(flags, 1),
            Resume => assert!(flags == 33 || flags == 49),
            CheckPublished => assert_eq!(flags & 60, 60),
            Ordinary => assert!(!f(5) && (f(3) || (!f(4) && !f(6) && !f(1)))),
            Lock => assert!(f(1) || f(4) || f(5) || f(6)),
        }
    }
}

/// The vault owns authentication, scope and byte comparisons. This step
/// decides which comparison is sufficient and which evidence must wait
/// for a later recovery attempt. (0, 0) means no local body is available.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Revision {
    Conflict,
    Exact,
    Prefix,
    Ahead,
}

pub fn compare_revision(
    generation: i64,
    count: i64,
    witness_generation: i64,
    witness_count: i64,
) -> Revision {
    use Revision::*;
    let valid = |g, n| (1..=0x1f_ffff_ffff_ffff_i64).contains(&g) && (0..=2048).contains(&n);
    if !valid(witness_generation, witness_count) {
        return Conflict;
    }
    if generation == 0 && count == 0 {
        return Ahead;
    }
    if !valid(generation, count) {
        return Conflict;
    }
    // A migrated first generation may already contain many ids. Later
    // writes advance only if at least one id is appended per generation.
    if generation == witness_generation {
        return if count == witness_count {
            Exact
        } else {
            Conflict
        };
    }
    if generation > witness_generation {
        return if count - witness_count >= generation - witness_generation {
            Prefix
        } else {
            Conflict
        };
    }
    // A newer authenticated marker remains a lower bound. It never grants
    // permission to open the older body, including a divergent branch.
    Ahead
}

#[test]
fn revision_coverage_is_cumulative_and_cannot_grant_on_a_missing_body() {
    use Revision::*;
    let plan = compare_revision;
    assert_eq!(plan(0, 0, 1, 0), Ahead);
    assert_eq!(plan(0, 1, 1, 0), Conflict);
    assert_eq!(plan(1, 500, 1, 500), Exact);
    assert_eq!(plan(1, 500, 1, 490), Conflict);
    assert_eq!(plan(4, 504, 1, 500), Prefix);
    assert_eq!(plan(4, 502, 1, 500), Conflict);
    assert_eq!(plan(2, 1, 1, 1), Conflict);
    assert_eq!(plan(8, 81, 9, 80), Ahead);
    assert_eq!(plan(1, 0, 2, 1), Ahead);
    assert_eq!(plan(0, 0, 1, 2048), Ahead);
    for invalid in [i64::MIN, -1, 0, 1 << 53, i64::MAX] {
        assert_eq!(plan(0, 0, invalid, 1), Conflict);
        assert_eq!(plan(invalid, 1, 1, 0), Conflict);
    }
    for invalid in [i64::MIN, -1, 2049, i64::MAX] {
        assert_eq!(plan(0, 0, 1, invalid), Conflict);
        assert_eq!(plan(1, invalid, 1, 0), Conflict);
    }
}
