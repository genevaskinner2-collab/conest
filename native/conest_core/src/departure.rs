//! Choose all signed departure cutoffs applicable to one author's grant.
//! Each bit is one parent of a verified membership transition. Authentication
//! of the records, checkpoint IDs and the author's chain stays in the journal.

#[derive(Clone, Copy, Debug, Default)]
pub struct Transition {
    pub parents: u16,
    /// Parents descended from the event and still on the same admission.
    pub eligible: u16,
    pub pinned: u16,
    pub projected: u16,
    pub automatic: u16,
    pub left: u16,
    pub direct: bool,
    /// A later signed checkpoint during uninterrupted absence.
    pub repaired: bool,
    pub revoked: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Invalid;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum Verdict {
    CheckSelected = 0,
    CheckProvisional = 1,
    Deny = 2,
}

pub struct Grant {
    sibling: bool,
    suspended: bool,
    selected: bool,
    denied: bool,
}

impl Grant {
    pub fn new(sibling: bool, suspended: bool) -> Self {
        Self {
            sibling,
            suspended,
            selected: false,
            denied: false,
        }
    }

    /// Returns true if this transition's checkpoint must be checked. The
    /// final verdict is required even if one or more checkpoints were chosen.
    pub fn include(&mut self, row: Transition) -> Result<bool, Invalid> {
        if !(1..=16).contains(&row.parents)
            || u32::from(row.eligible | row.pinned | row.automatic) >= (1 << row.parents)
            || row.projected & !row.pinned != 0
            || row.left & !row.automatic != 0
            || (row.direct && row.repaired)
            || (!self.sibling && (row.automatic != 0 || row.revoked))
        {
            self.denied = true;
            return Err(Invalid);
        }
        let pinned = row.pinned & row.eligible != 0;
        if !pinned && row.automatic & row.eligible == 0 {
            return Ok(false);
        }
        let left = row.left & row.eligible != 0;
        if row.direct || (pinned && !left && row.repaired) {
            self.selected = true;
            return Ok(true);
        }
        // A projected departure on any applicable branch rules out the
        // provisional exception for a legacy live-only sibling.
        let provisional = self.suspended
            && self.sibling
            && !left
            && row.projected & row.eligible == 0
            && (pinned || row.revoked);
        self.denied |= !provisional;
        Ok(false)
    }

    pub fn finish(self) -> Verdict {
        if self.denied {
            Verdict::Deny
        } else if self.suspended && !self.selected {
            Verdict::CheckProvisional
        } else {
            Verdict::CheckSelected
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MIXED: Transition = Transition {
        parents: 16,
        eligible: 0x8001,
        pinned: 0x8000,
        projected: 0x8000,
        automatic: 1,
        left: 0,
        direct: false,
        repaired: false,
        revoked: true,
    };

    #[test]
    fn every_parent_counts_within_its_own_grant() {
        for (row, selected, verdict) in [
            (MIXED, false, Verdict::Deny),
            (
                Transition {
                    eligible: 1,
                    ..MIXED
                },
                false,
                Verdict::CheckProvisional,
            ),
            (
                Transition {
                    repaired: true,
                    ..MIXED
                },
                true,
                Verdict::CheckSelected,
            ),
            (
                Transition {
                    repaired: true,
                    left: 1,
                    ..MIXED
                },
                false,
                Verdict::Deny,
            ),
            (
                Transition {
                    direct: true,
                    left: 1,
                    ..MIXED
                },
                true,
                Verdict::CheckSelected,
            ),
            (
                Transition {
                    direct: true,
                    eligible: 0,
                    ..MIXED
                },
                false,
                Verdict::CheckProvisional,
            ),
        ] {
            let mut grant = Grant::new(true, true);
            assert_eq!(grant.include(row), Ok(selected));
            assert_eq!(grant.finish(), verdict);
        }
    }

    #[test]
    fn a_single_unfenced_departure_denies_in_both_orders() {
        let direct = Transition {
            direct: true,
            ..MIXED
        };
        for order in [[MIXED, direct], [direct, MIXED]] {
            let mut grant = Grant::new(true, true);
            for row in order {
                assert_eq!(grant.include(row), Ok(row.direct));
            }
            assert_eq!(grant.finish(), Verdict::Deny);
        }
    }

    #[test]
    fn malformed_evidence_never_allows() {
        for row in [
            Transition {
                parents: 0,
                ..MIXED
            },
            Transition {
                parents: 17,
                ..MIXED
            },
            Transition {
                parents: 15,
                ..MIXED
            },
            Transition {
                projected: 1,
                ..MIXED
            },
            Transition { left: 2, ..MIXED },
            Transition {
                direct: true,
                repaired: true,
                ..MIXED
            },
        ] {
            let mut grant = Grant::new(true, true);
            assert_eq!(grant.include(row), Err(Invalid));
            assert_eq!(grant.finish(), Verdict::Deny);
        }
        assert_eq!(Grant::new(false, true).include(MIXED), Err(Invalid));
    }
}
