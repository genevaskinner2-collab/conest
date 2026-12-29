use conest_core::mesh::{BudgetSlot, BudgetUse, Mode, Permission};

/// Reuse = 0, vacant = 1, retire ordinal i = 2+i. Refusal and malformed
/// requests are distinct, and neither permits a new account allowance.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_budget_v1(
    occupied: i64,
    same_owner: i64,
    outstanding: i64,
    waiting: i64,
    spent: i64,
    throttled: i64,
) -> i64 {
    let (Ok(count), 0..=1, Ok(outstanding), Ok(waiting), Ok(spent), Ok(throttled)) = (
        u8::try_from(occupied),
        same_owner,
        u16::try_from(outstanding),
        u16::try_from(waiting),
        u16::try_from(spent),
        u16::try_from(throttled),
    ) else {
        return -2;
    };
    let usage = BudgetUse {
        outstanding,
        waiting,
        spent,
        throttled,
    };
    match usage.select(count, same_owner == 1) {
        Some(BudgetSlot::Reuse) => 0,
        Some(BudgetSlot::Vacant) => 1,
        Some(BudgetSlot::Retire(index)) => 2 + i64::from(index),
        Some(BudgetSlot::Refuse) => -1,
        None => -2,
    }
}

/// No selection = -1. Explicit off, merge and relay have stable wire codes
/// 0..=2. Unsupported imports never turn into legacy grants.
#[unsafe(no_mangle)]
pub extern "C" fn conest_mesh_owner_v1(flags: i64, choice: i64) -> i64 {
    if !(0..=31).contains(&flags) {
        return -2;
    }
    let choice = match choice {
        -1 => None,
        0 => Some(Mode::Off),
        1 => Some(Mode::Merge),
        2 => Some(Mode::Relay),
        _ => return -2,
    };
    let policy = Permission {
        current_link: flags & 1 != 0,
        supported: flags & 2 != 0,
        owner_present: flags & 4 != 0,
        owner_matches: flags & 8 != 0,
        keep_legacy: flags & 16 != 0,
    };
    match policy.resolve(choice) {
        Mode::Off => 0,
        Mode::Merge => 1,
        Mode::Relay => 2,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_foreign_modes_and_grants_only_current_owner() {
        assert_eq!(conest_mesh_owner_v1(31, -1), 1);
        assert_eq!(conest_mesh_owner_v1(15, 2), 2);
        for bit in [1, 2, 4, 8] {
            assert_eq!(conest_mesh_owner_v1(31 ^ bit, 2), 0);
        }
        for (flags, code) in [(-1, 0), (32, -1), (31, 3), (0, -2)] {
            assert_eq!(conest_mesh_owner_v1(flags, code), -2);
        }
    }

    #[test]
    fn rejects_malformed_budget_states_before_truncating() {
        for bad in [-1, 65536, i64::MAX] {
            assert_eq!(conest_mesh_budget_v1(16, 0, 0, 0, bad, 0), -2);
            assert_eq!(conest_mesh_budget_v1(bad, 1, 0, 0, 0, 0), -2);
        }
        assert_eq!(conest_mesh_budget_v1(16, 0, 1, 2, 4, 8), 6);
        assert_eq!(conest_mesh_budget_v1(16, 0, 1, 2, 4, 65528), -1);
        assert_eq!(conest_mesh_budget_v1(16, 2, 0, 0, 0, 0), -2);
        assert_eq!(conest_mesh_budget_v1(1, 1, 0, 0, 0, 0), 0);
    }
}
