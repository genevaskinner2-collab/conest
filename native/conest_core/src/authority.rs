//! Deterministic authority for an account revoking a projected device.
//! Each bit is a device of the signed group in ascending device-ID order.
//! The caller verifies the signed profiles, account lists and ancestry.
//! No clock, local routes or contact book participates in the election.

#[derive(Clone, Copy, Debug)]
pub struct Projection {
    pub members: u16,
    pub capable: u16,
    pub owner: u16,
    pub admins: u16,
}

#[derive(Clone, Copy, Debug)]
pub struct Account {
    pub projected: u16,
    pub revoked: u16,
    pub excluded: u16,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Deputy {
    pub signer: u16,
    pub removed: u16,
    pub handoff: bool,
}

impl Projection {
    /// Old validators reject a non-owner handoff or a sibling's removal of
    /// another admin. Only authorize the exception in an all-capable group.
    pub fn deputy(self, account: Account) -> Option<Deputy> {
        if self.members != self.capable
            || !self.owner.is_power_of_two()
            || self.owner & self.admins != 0
            || (self.owner | self.admins | account.projected) & !self.members != 0
        {
            return None;
        }
        // Revocation IDs are account-scoped, even when a different member
        // has the same device ID as an entry in the revoked list.
        let removed = account.projected & account.revoked;
        if removed == 0 {
            return None;
        }
        let handoff = removed & self.owner != 0;
        let mut eligible = account.projected & !(self.owner | removed | account.excluded);
        if handoff {
            eligible &= self.admins;
        }
        if eligible == 0 {
            return None;
        }
        Some(Deputy {
            signer: 1 << eligible.trailing_zeros(),
            removed,
            handoff,
        })
    }
}

/// Positions refer to the union of the previous and proposed signed groups
/// (at most 16 devices in each). An ordinary admin can remove moderators and
/// members or add ordinary members, but cannot change a retained role.
#[derive(Clone, Copy, Debug)]
pub struct Roles {
    pub admins: u32,
    pub moderators: u32,
}

impl Roles {
    pub fn permits_admin_update(
        self,
        actor: u32,
        next: Roles,
        next_members: u32,
        policy_changed: bool,
    ) -> bool {
        !policy_changed
            && actor.is_power_of_two()
            && actor & self.admins != 0
            && self.admins & self.moderators == 0
            && (next.admins | next.moderators) & !next_members == 0
            && next.admins == self.admins
            && next.moderators == self.moderators & next_members
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn admins_can_remove_moderators_but_never_change_a_retained_role() {
        let before = Roles {
            admins: 6,
            moderators: 8,
        };
        let remove = Roles {
            admins: 6,
            moderators: 0,
        };
        assert!(before.permits_admin_update(2, remove, 7, false));
        assert!(!before.permits_admin_update(2, remove, 15, false));
        assert!(!before.permits_admin_update(8, before, 15, false));
        assert!(!before.permits_admin_update(2, before, 15, true));
        assert!(!before.permits_admin_update(
            2,
            Roles {
                admins: 2,
                moderators: 8
            },
            11,
            false
        ));
        assert!(!before.permits_admin_update(
            2,
            Roles {
                admins: 22,
                moderators: 8
            },
            31,
            false
        ));
        assert!(!before.permits_admin_update(
            2,
            Roles {
                admins: 6,
                moderators: 24
            },
            31,
            false
        ));
        assert!(before.permits_admin_update(2, before, 31, false));
    }

    const GROUP: Projection = Projection {
        members: 0b1111,
        capable: 0b1111,
        owner: 1,
        admins: 0b1100,
    };

    #[test]
    fn revocation_is_account_scoped_and_has_one_signer() {
        let account = Account {
            projected: 0b1110,
            revoked: 0b1001,
            excluded: 0,
        };
        assert_eq!(
            GROUP.deputy(account),
            Some(Deputy {
                signer: 2,
                removed: 8,
                handoff: false,
            })
        );
        assert_eq!(
            GROUP.deputy(Account {
                revoked: 1,
                ..account
            }),
            None
        );
        assert_eq!(
            GROUP.deputy(Account {
                revoked: 14,
                ..account
            }),
            None
        );
        assert_eq!(
            Projection {
                capable: 14,
                ..GROUP
            }
            .deputy(account),
            None
        );
    }

    #[test]
    fn handoff_requires_an_eligible_projected_admin_of_the_owner_account() {
        let account = Account {
            projected: 0b1111,
            revoked: 1,
            excluded: 4,
        };
        assert_eq!(
            GROUP.deputy(account),
            Some(Deputy {
                signer: 8,
                removed: 1,
                handoff: true,
            })
        );
        assert_eq!(
            GROUP.deputy(Account {
                projected: 7,
                ..account
            }),
            None
        );
        assert_eq!(
            GROUP.deputy(Account {
                revoked: 9,
                ..account
            }),
            None
        );
    }

    #[test]
    fn every_four_device_election_matches_the_sorted_reference() {
        for projected in 0..16 {
            for revoked in 0..16 {
                for excluded in 0..16 {
                    let account = Account {
                        projected,
                        revoked,
                        excluded,
                    };
                    let removed = projected & revoked;
                    let handoff = removed & GROUP.owner != 0;
                    let expected = [2, 4, 8].into_iter().find(|&device| {
                        removed != 0
                            && projected & device != 0
                            && (revoked | excluded) & device == 0
                            && (!handoff || GROUP.admins & device != 0)
                    });
                    assert_eq!(
                        GROUP.deputy(account),
                        expected.map(|signer| Deputy {
                            signer,
                            removed,
                            handoff
                        })
                    );
                }
            }
        }
    }
}
