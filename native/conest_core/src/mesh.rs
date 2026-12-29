//! Opaque local carrier ownership. Account names, addresses and link keys
//! stay in the application. A result cannot open a session or authorize a peer.

pub const CAPACITY: u8 = 16;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum BudgetSlot {
    Reuse,
    Vacant,
    Retire(u8),
    Refuse,
}

/// Slots are in least-recently-used order for one network. In-flight server
/// results can still establish a wait, even after the last token refills.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct BudgetUse {
    pub outstanding: u16,
    pub waiting: u16,
    pub spent: u16,
    pub throttled: u16,
}

impl BudgetUse {
    pub fn select(self, occupied: u8, same_owner: bool) -> Option<BudgetSlot> {
        let protected = self.outstanding | self.waiting | self.spent | self.throttled;
        if occupied > CAPACITY
            || (same_owner && occupied == 0)
            || (protected as u32 >> occupied) != 0
        {
            return None;
        }
        Some(if same_owner {
            BudgetSlot::Reuse
        } else if occupied < CAPACITY {
            BudgetSlot::Vacant
        } else if protected == u16::MAX {
            BudgetSlot::Refuse
        } else {
            BudgetSlot::Retire(protected.trailing_ones() as u8)
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Off,
    Merge,
    Relay,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Permission {
    pub current_link: bool,
    pub supported: bool,
    pub owner_present: bool,
    pub owner_matches: bool,
    pub keep_legacy: bool,
}

impl Permission {
    /// An explicit restriction wins over the inherited default, even when
    /// the provider has signed in to a different account in the same slot.
    pub fn resolve(self, choice: Option<Mode>) -> Mode {
        if !self.current_link || !self.supported || !self.owner_present {
            return Mode::Off;
        }
        match choice {
            Some(mode) if self.owner_matches => mode,
            None if self.keep_legacy => Mode::Merge,
            _ => Mode::Off,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retaining_a_named_wait_does_not_consume_a_new_slot() {
        let all = BudgetUse {
            waiting: u16::MAX,
            ..Default::default()
        };
        assert_eq!(all.select(16, true), Some(BudgetSlot::Reuse));
        assert_eq!(all.select(16, false), Some(BudgetSlot::Refuse));
        assert_eq!(all.select(15, false), None);
        let empty = BudgetUse::default();
        assert_eq!(empty.select(0, true), None);
        assert_eq!(empty.select(0, false), Some(BudgetSlot::Vacant));
        assert_eq!(empty.select(17, false), None);
    }

    #[test]
    fn preserve_in_flight_requests_debt_pacing_and_server_waits() {
        let mut state = BudgetUse {
            outstanding: 0x1111,
            waiting: 0x2222,
            spent: 0x4444,
            throttled: 0x8888,
        };
        assert_eq!(state.select(16, false), Some(BudgetSlot::Refuse));
        state.throttled &= !(1 << 15);
        assert_eq!(state.select(16, false), Some(BudgetSlot::Retire(15)));
        state.spent &= !(1 << 2);
        assert_eq!(state.select(16, false), Some(BudgetSlot::Retire(2)));
    }

    #[test]
    fn link_or_owner_replacement_cannot_inherit_a_grant() {
        let mut p = Permission {
            current_link: true,
            supported: true,
            owner_present: true,
            owner_matches: true,
            keep_legacy: true,
        };
        assert_eq!(p.resolve(None), Mode::Merge);
        assert_eq!(p.resolve(Some(Mode::Off)), Mode::Off);
        assert_eq!(p.resolve(Some(Mode::Relay)), Mode::Relay);
        p.owner_matches = false;
        assert_eq!(p.resolve(Some(Mode::Relay)), Mode::Off);
        p.keep_legacy = false;
        assert_eq!(p.resolve(None), Mode::Off);
        p.current_link = false;
        p.owner_matches = true;
        assert_eq!(p.resolve(Some(Mode::Merge)), Mode::Off);
    }
}
