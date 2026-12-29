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
        // Never overwrite the sole newer intent while repairing its peer.
        if mirror[1..].contains(&Current) {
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
