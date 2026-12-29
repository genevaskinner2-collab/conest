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

/// A proposed signed membership transition in the same ordinal space
/// as the previous projection. The ordering is relative to the newest
/// list pinned by *any* parent for the signing account.
#[derive(Clone, Copy, Debug)]
pub struct DeputyChange {
    pub actor: u16,
    pub members: u16,
    pub owner: u16,
    pub admins: u16,
    pub moderators: u16,
    pub pin_order: std::cmp::Ordering,
    pub owner_account: bool,
    pub resolving: bool,
}

impl Projection {
    /// A sibling may only pin its own revocations. Resolving multiple
    /// branches additionally requires a handoff, which can reuse the
    /// newest pinned list if a branch has already seen that revocation.
    pub fn permits_deputy_change(
        self,
        account: Account,
        moderators: u16,
        change: DeputyChange,
    ) -> bool {
        let Some(deputy) = self.deputy(account) else {
            return false;
        };
        let owner = if deputy.handoff {
            if !change.owner_account || change.pin_order.is_lt() {
                return false;
            }
            deputy.signer
        } else {
            if change.resolving || !change.pin_order.is_gt() {
                return false;
            }
            self.owner
        };
        change.actor == deputy.signer
            && change.owner == owner
            && change.members == self.members & !deputy.removed
            && change.admins == self.admins & !owner & change.members
            && change.moderators == moderators & change.members
    }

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
    fn sibling_can_only_pin_a_newer_list_and_remove_the_exact_revocations() {
        let account = Account {
            projected: 12,
            revoked: 8,
            excluded: 0,
        };
        let change = DeputyChange {
            actor: 4,
            members: 7,
            owner: 1,
            admins: 4,
            moderators: 2,
            pin_order: std::cmp::Ordering::Greater,
            owner_account: false,
            resolving: false,
        };
        let accepts = |proposal| GROUP.permits_deputy_change(account, 2, proposal);
        assert!(accepts(change));
        for denied in [
            DeputyChange { actor: 8, ..change },
            DeputyChange { owner: 4, ..change },
            DeputyChange {
                members: 5,
                ..change
            },
            DeputyChange {
                members: 15,
                ..change
            },
            DeputyChange {
                members: 23,
                ..change
            },
            DeputyChange {
                admins: 6,
                ..change
            },
            DeputyChange {
                admins: 0,
                ..change
            },
            DeputyChange {
                moderators: 0,
                ..change
            },
            DeputyChange {
                resolving: true,
                ..change
            },
            DeputyChange {
                pin_order: std::cmp::Ordering::Equal,
                ..change
            },
        ] {
            assert!(!accepts(denied));
        }
    }

    #[test]
    fn an_owner_handoff_may_resolve_only_with_a_current_pin_and_exact_roles() {
        let account = Account {
            projected: 13,
            revoked: 1,
            excluded: 0,
        };
        let change = DeputyChange {
            actor: 4,
            members: 14,
            owner: 4,
            admins: 8,
            moderators: 2,
            pin_order: std::cmp::Ordering::Equal,
            owner_account: true,
            resolving: true,
        };
        let accepts = |proposal| GROUP.permits_deputy_change(account, 2, proposal);
        assert!(accepts(change));
        for denied in [
            DeputyChange { actor: 8, ..change },
            DeputyChange { owner: 8, ..change },
            DeputyChange {
                admins: 12,
                ..change
            },
            DeputyChange {
                moderators: 0,
                ..change
            },
            DeputyChange {
                owner_account: false,
                ..change
            },
            DeputyChange {
                pin_order: std::cmp::Ordering::Less,
                ..change
            },
        ] {
            assert!(!accepts(denied));
        }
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
