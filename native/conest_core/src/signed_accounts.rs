//! Validate the account projections of one signed membership record.
//! Inputs come only from the verified lists and their signed ancestry.
//! Bit i is certificate i in that account's pinned list. The exclusion
//! masks instead index the prior exclusions, even for now absent devices.

pub const LIMIT: usize = 16;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Role {
    #[default]
    Member,
    Moderator,
    Admin,
    Owner,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Confirmation {
    Off,
    Required,
    Enabling,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum Refusal {
    Invalid = -1,
    Disabled = 1,
    Unlisted = 2,
    Withdrawal = 3,
    Inactive = 4,
    WrongRole = 5,
    MissingOwner = 6,
    UnexpectedOwner = 7,
    MultipleOwners = 8,
    Incomplete = 9,
    DeviceOnly = 10,
}

/// Facts about one proposed account across all direct parents of a
/// signed membership record. An admission may be inherited only when
/// every parent holds the same grant and the proposed key still matches.
#[derive(Clone, Copy, Debug, Default)]
pub struct AccountChange {
    pub parents: u8,
    pub holders: u8,
    pub matching_keys: u8,
    pub matching_grants: u8,
    pub role: Role,
    pub previous_role: Option<Role>,
    pub folded: u8,
    pub limited: bool,
    pub banned: bool,
    pub has_grant: bool,
    pub has_upgrade: bool,
    pub changed_pin: bool,
    pub newer_pin: bool,
    pub changed_policy: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i64)]
pub enum Change {
    New = 0,
    VerifyFold = 1,
    Retained = 2,
    CheckApprovals = 3,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i64)]
pub enum ChangeRefusal {
    Invalid = -1,
    Key = -2,
    Grant = -3,
    UnexpectedGrant = -4,
    UnexpectedUpgrade = -5,
    Role = -6,
    Admin = -7,
    StalePin = -8,
    Banned = -9,
    MultipleFolds = -10,
    Elevated = -11,
    InvalidNew = -12,
}

impl AccountChange {
    pub fn classify(self) -> Result<Change, ChangeRefusal> {
        use ChangeRefusal as Deny;
        if !(1..=LIMIT).contains(&usize::from(self.parents))
            || self.holders > self.parents
            || self.matching_keys > self.holders
            || self.matching_grants > self.holders
            || (!self.has_grant && self.matching_grants != 0)
            || self.folded as usize > LIMIT
            || (self.holders != 0 && self.folded != 0)
            || (self.previous_role.is_none() && (self.changed_policy || self.changed_pin))
            || (self.newer_pin && !self.changed_pin)
        {
            return Err(Deny::Invalid);
        }
        if self.holders == 0 {
            if self.banned {
                return Err(Deny::Banned);
            }
            if self.folded > 1 {
                return Err(Deny::MultipleFolds);
            }
            if self.folded == 1 {
                // The caller must still check the signed upgrade, inherited
                // role, certificate and the original device's admission.
                return Ok(Change::VerifyFold);
            }
            if self.limited && self.role != Role::Member {
                return Err(Deny::Elevated);
            }
            if self.has_upgrade || self.has_grant {
                return Err(Deny::InvalidNew);
            }
            return Ok(Change::New);
        }

        if self.matching_keys != self.holders {
            return Err(Deny::Key);
        }
        if self.holders == self.parents {
            if self.matching_grants != self.holders {
                return Err(Deny::Grant);
            }
        } else if self.has_grant {
            return Err(Deny::UnexpectedGrant);
        }
        if self.has_upgrade {
            return Err(Deny::UnexpectedUpgrade);
        }
        if let (true, Some(previous)) = (self.limited, self.previous_role) {
            if self.role != previous {
                return Err(Deny::Role);
            }
            if self.role != Role::Member && (self.changed_pin || self.changed_policy) {
                return Err(Deny::Admin);
            }
            if self.changed_pin && !self.newer_pin {
                return Err(Deny::StalePin);
            }
            return Ok(Change::CheckApprovals);
        }
        Ok(Change::Retained)
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Account {
    pub role: Role,
    pub compromised: bool,
    pub limited: bool,
    pub listed: u16,
    pub approval_count: u16,
    pub projection_count: u16,
    pub approved: u16,
    pub excluded: u16,
    pub revoked: u16,
    pub previously_approved: u16,
    pub dropped_exclusions: u16,
    pub revoked_exclusions: u16,
    pub projected: u16,
    pub matching: u16,
    pub owner: u16,
    pub admins: u16,
    pub moderators: u16,
    pub device_only: u16,
}

impl Account {
    fn check(&self, confirmation: Confirmation) -> Result<(), Refusal> {
        let listed_facts = self.approved
            | self.excluded
            | self.revoked
            | self.previously_approved
            | self.projected
            | self.device_only;
        if self.listed & self.listed.wrapping_add(1) != 0
            || listed_facts & !self.listed != 0
            || self.approval_count > 16
            || self.projection_count > 16
            || (self.owner | self.admins | self.moderators | self.matching) & !self.projected != 0
            || self.owner.count_ones() > 1
            || self.owner & (self.admins | self.moderators) != 0
            || self.admins & self.moderators != 0
            || self.projected & self.device_only != 0
        {
            return Err(Refusal::Invalid);
        }
        if confirmation == Confirmation::Off && self.approval_count != 0 {
            return Err(Refusal::Disabled);
        }
        if self.approved.count_ones() != u32::from(self.approval_count) {
            return Err(Refusal::Unlisted);
        }
        let present = self.listed & !(self.excluded | self.revoked);
        // A limited writer may remove a departed or excluded approval.
        // Exclusions themselves remain until a signed revocation.
        if self.limited
            && (self.previously_approved & present & !self.approved != 0
                || self.dropped_exclusions & !self.revoked_exclusions != 0)
        {
            return Err(Refusal::Withdrawal);
        }
        let effective = if self.compromised {
            0
        } else if confirmation == Confirmation::Off {
            present
        } else {
            present & self.approved
        };
        if self.projected.count_ones() != u32::from(self.projection_count)
            || self.projected & !(effective & self.matching) != 0
        {
            return Err(Refusal::Inactive);
        }
        if self.role != Role::Owner && self.owner != 0 {
            return Err(Refusal::UnexpectedOwner);
        }
        let roles_match = match self.role {
            Role::Member => self.admins | self.moderators == 0,
            Role::Moderator => self.moderators == self.projected,
            Role::Admin => self.admins == self.projected,
            Role::Owner => self.owner | self.admins == self.projected,
        };
        if !roles_match {
            return Err(Refusal::WrongRole);
        }
        if self.role == Role::Owner && self.owner == 0 {
            return Err(Refusal::MissingOwner);
        }
        Ok(())
    }
}

/// One verdict for all accounts. Never publish partial membership results.
pub fn validate(accounts: &[Account], confirmation: Confirmation) -> Result<(), Refusal> {
    if accounts.len() > LIMIT {
        return Err(Refusal::Invalid);
    }
    let mut owners = 0;
    for account in accounts {
        account.check(confirmation)?;
        owners += usize::from(account.role == Role::Owner);
    }
    if owners > 1 {
        return Err(Refusal::MultipleOwners);
    }
    if confirmation == Confirmation::Enabling
        && accounts
            .iter()
            .any(|a| a.approved != a.listed & !(a.revoked | a.excluded))
    {
        return Err(Refusal::Incomplete);
    }
    if accounts.iter().any(|a| a.device_only != 0) {
        return Err(Refusal::DeviceOnly);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retained_account_requires_matching_grants_in_every_parent() {
        let mut row = AccountChange {
            parents: 16,
            holders: 16,
            matching_keys: 16,
            matching_grants: 16,
            has_grant: true,
            ..Default::default()
        };
        assert_eq!(row.classify(), Ok(Change::Retained));
        row.matching_keys -= 1;
        assert_eq!(row.classify(), Err(ChangeRefusal::Key));
        row.matching_grants -= 1;
        row.matching_keys += 1;
        assert_eq!(row.classify(), Err(ChangeRefusal::Grant));
        row.holders -= 1;
        row.matching_keys -= 1;
        assert_eq!(row.classify(), Err(ChangeRefusal::UnexpectedGrant));
        row.has_grant = false;
        row.matching_grants = 0;
        assert_eq!(row.classify(), Ok(Change::Retained));
        row.has_upgrade = true;
        assert_eq!(row.classify(), Err(ChangeRefusal::UnexpectedUpgrade));
    }

    #[test]
    fn an_account_fold_always_requires_separate_proof_verification() {
        let mut row = AccountChange {
            parents: 1,
            limited: true,
            ..Default::default()
        };
        assert_eq!(row.classify(), Ok(Change::New));
        row.role = Role::Admin;
        assert_eq!(row.classify(), Err(ChangeRefusal::Elevated));
        row.folded = 1;
        assert_eq!(row.classify(), Ok(Change::VerifyFold));
        row.folded = 2;
        assert_eq!(row.classify(), Err(ChangeRefusal::MultipleFolds));
        row.banned = true;
        assert_eq!(row.classify(), Err(ChangeRefusal::Banned));
    }

    #[test]
    fn limited_writers_cannot_replace_admin_policy_or_roll_back_a_pin() {
        let mut row = AccountChange {
            parents: 1,
            holders: 1,
            matching_keys: 1,
            matching_grants: 1,
            has_grant: true,
            previous_role: Some(Role::Member),
            limited: true,
            changed_policy: true,
            ..Default::default()
        };
        assert_eq!(row.classify(), Ok(Change::CheckApprovals));
        row.changed_pin = true;
        assert_eq!(row.classify(), Err(ChangeRefusal::StalePin));
        row.newer_pin = true;
        assert_eq!(row.classify(), Ok(Change::CheckApprovals));
        row.role = Role::Moderator;
        assert_eq!(row.classify(), Err(ChangeRefusal::Role));
        row.previous_role = Some(Role::Moderator);
        assert_eq!(row.classify(), Err(ChangeRefusal::Admin));
        row.limited = false;
        assert_eq!(row.classify(), Ok(Change::Retained));
    }
    use Confirmation::*;

    fn desk() -> Account {
        Account {
            listed: 3,
            approval_count: 1,
            projection_count: 1,
            approved: 1,
            projected: 1,
            matching: 1,
            ..Account::default()
        }
    }

    #[test]
    fn approval_switch_covers_even_unprojected_siblings() {
        let mut a = desk();
        assert_eq!(validate(&[a], Off), Err(Refusal::Disabled));
        assert_eq!(validate(&[a], Required), Ok(()));
        assert_eq!(validate(&[a], Enabling), Err(Refusal::Incomplete));
        a.revoked = 2;
        assert_eq!(validate(&[a], Enabling), Ok(()));
        a.device_only = 2;
        assert_eq!(validate(&[a], Enabling), Err(Refusal::DeviceOnly));
        a.device_only = 0;
        a.approval_count = 2;
        assert_eq!(validate(&[a], Required), Err(Refusal::Unlisted));
    }

    #[test]
    fn limited_writer_cannot_erase_a_prior_absent_exclusion() {
        let mut a = desk();
        a.limited = true;
        a.previously_approved = 3;
        assert_eq!(validate(&[a], Required), Err(Refusal::Withdrawal));
        a.excluded = 2;
        assert_eq!(validate(&[a], Required), Ok(()));
        a.dropped_exclusions = 0x8000;
        a.revoked_exclusions = 1;
        assert_eq!(validate(&[a], Required), Err(Refusal::Withdrawal));
        a.revoked_exclusions = 0x8000;
        assert_eq!(validate(&[a], Required), Ok(()));
    }

    #[test]
    fn a_mismatch_anywhere_rejects_the_whole_record() {
        let mut rows = [desk(); LIMIT];
        assert_eq!(validate(&rows, Required), Ok(()));
        rows[15].matching = 0;
        assert_eq!(validate(&rows, Required), Err(Refusal::Inactive));
        rows[15] = desk();
        rows[15].compromised = true;
        assert_eq!(validate(&rows, Required), Err(Refusal::Inactive));
        rows[15] = desk();
        rows[15].projection_count = 2;
        assert_eq!(validate(&rows, Required), Err(Refusal::Inactive));
        rows[15] = desk();
        rows[15].admins = 1;
        assert_eq!(validate(&rows, Required), Err(Refusal::WrongRole));
        assert_eq!(
            validate(&[desk(); LIMIT + 1], Required),
            Err(Refusal::Invalid)
        );
    }

    #[test]
    fn owner_projects_one_owner_and_only_admin_siblings() {
        let mut a = Account {
            listed: u16::MAX,
            projected: 0x8001,
            matching: 0x8001,
            projection_count: 2,
            role: Role::Owner,
            owner: 0x8000,
            admins: 1,
            ..Account::default()
        };
        assert_eq!(validate(&[a], Off), Ok(()));
        assert_eq!(validate(&[a, a], Off), Err(Refusal::MultipleOwners));
        a.admins = 0;
        assert_eq!(validate(&[a], Off), Err(Refusal::WrongRole));
        a.owner = 0;
        a.admins = 0x8001;
        assert_eq!(validate(&[a], Off), Err(Refusal::MissingOwner));
        a.role = Role::Admin;
        assert_eq!(validate(&[a], Off), Ok(()));
    }
}
