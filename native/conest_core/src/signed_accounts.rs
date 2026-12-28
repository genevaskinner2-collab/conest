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
