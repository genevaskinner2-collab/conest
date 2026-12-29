use conest_core::signed_accounts::{Account, Confirmation, LIMIT, Refusal, Role, validate};

const WIDTH: usize = 16;

fn check(input: &[u16], mode: u8) -> Result<(), Refusal> {
    let confirmation = match mode {
        0 => Confirmation::Off,
        1 => Confirmation::Required,
        2 => Confirmation::Enabling,
        _ => return Err(Refusal::Invalid),
    };
    let mut accounts = [Account::default(); LIMIT];
    for (row, account) in input.chunks_exact(WIDTH).zip(&mut accounts) {
        let flags = row[0];
        if flags > 15 {
            return Err(Refusal::Invalid);
        }
        *account = Account {
            role: match flags & 3 {
                0 => Role::Member,
                1 => Role::Moderator,
                2 => Role::Admin,
                _ => Role::Owner,
            },
            compromised: flags & 4 != 0,
            limited: flags & 8 != 0,
            listed: row[1],
            approval_count: row[2],
            projection_count: row[3],
            approved: row[4],
            excluded: row[5],
            revoked: row[6],
            previously_approved: row[7],
            dropped_exclusions: row[8],
            revoked_exclusions: row[9],
            projected: row[10],
            matching: row[11],
            owner: row[12],
            admins: row[13],
            moderators: row[14],
            device_only: row[15],
        };
    }
    validate(&accounts[..input.len() / WIDTH], confirmation)
}

/// One fixed-width row per signed account. No device IDs or keys cross the
/// boundary. Zero accepts the entire record, positive codes explain a
/// refusal, and -1 rejects malformed input.
///
/// # Safety
/// The caller lends `words` initialized, aligned u16 values for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_signed_accounts_v1(
    input: *const u16,
    words: usize,
    mode: u8,
) -> i32 {
    if input.is_null()
        || !input.is_aligned()
        || !(WIDTH..=WIDTH * LIMIT).contains(&words)
        || !words.is_multiple_of(WIDTH)
    {
        return -1;
    }
    // SAFETY: bounded above, immutable and borrowed only for this call.
    let rows = unsafe { std::slice::from_raw_parts(input, words) };
    check(rows, mode).map_or_else(|error| error as i32, |()| 0)
}

/// Parent counts compare the proposed account with each signed parent.
/// Roles encode the proposed role in two bits and optional prior role
/// plus one above them. No keys, identifiers or proof bytes are borrowed.
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_account_change_v1(
    parents: i64,
    holders: i64,
    keys: i64,
    grants: i64,
    roles: i64,
    folded: i64,
    flags: i64,
) -> i64 {
    use conest_core::signed_accounts::{AccountChange, ChangeRefusal};
    if !(1..=LIMIT as i64).contains(&parents)
        || !(0..=parents).contains(&holders)
        || !(0..=holders).contains(&keys)
        || !(0..=holders).contains(&grants)
        || !(0..=19).contains(&roles)
        || !(0..=LIMIT as i64).contains(&folded)
        || !(0..=127).contains(&flags)
    {
        return ChangeRefusal::Invalid as i64;
    }
    const ROLES: [Role; 4] = [Role::Member, Role::Moderator, Role::Admin, Role::Owner];
    AccountChange {
        parents: parents as u8,
        holders: holders as u8,
        matching_keys: keys as u8,
        matching_grants: grants as u8,
        role: ROLES[(roles & 3) as usize],
        previous_role: (roles >= 4).then(|| ROLES[((roles >> 2) - 1) as usize]),
        folded: folded as u8,
        limited: flags & 1 != 0,
        banned: flags & 2 != 0,
        has_grant: flags & 4 != 0,
        has_upgrade: flags & 8 != 0,
        changed_pin: flags & 16 != 0,
        newer_pin: flags & 32 != 0,
        changed_policy: flags & 64 != 0,
    }
    .classify()
    .map_or_else(|error| error as i64, |change| change as i64)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(words: &[u16], mode: u8) -> i32 {
        // SAFETY: the slice supplies the exact initialized word count.
        unsafe { conest_group_signed_accounts_v1(words.as_ptr(), words.len(), mode) }
    }

    #[test]
    fn account_change_rejects_bad_counts_roles_and_impossible_evidence() {
        use super::conest_group_account_change_v1 as edit;
        assert_eq!(edit(2, 2, 2, 2, 4, 0, 5), 3);
        assert_eq!(edit(2, 2, 2, 1, 4, 0, 5), -3);
        assert_eq!(edit(1, 0, 0, 0, 0, 1, 12), 1);
        assert_eq!(edit(1, 2, 2, 2, 4, 0, 5), -1);
        assert_eq!(edit(0, 0, 0, 0, 4, 0, 5), -1);
        assert_eq!(edit(17, 1, 1, 0, 4, 0, 5), -1);
        assert_eq!(edit(2, -1, 1, 0, 4, 0, 5), -1);
        assert_eq!(edit(2, 2, 2, 2, 20, 0, 5), -1);
        assert_eq!(edit(2, 2, 2, 2, 19, 0, 5), 3);
        assert_eq!(edit(2, 2, 2, 2, 4, 0, 1), -1);
        assert_eq!(edit(2, 2, 2, 2, 4, 0, 37), -1);
        assert_eq!(edit(2, 2, 2, 2, 4, 0, 128), -1);
    }

    #[test]
    fn short_bad_and_oversize_commands_fail_closed() {
        assert_eq!(call(&[], 0), -1);
        assert_eq!(call(&[0; WIDTH - 1], 0), -1);
        assert_eq!(call(&[0; WIDTH + 1], 0), -1);
        assert_eq!(call(&[0; WIDTH * (LIMIT + 1)], 0), -1);
        assert_eq!(call(&[0; WIDTH], 3), -1);
        assert_eq!(call(&[16; WIDTH], 0), -1);
        let mut row = [0; WIDTH];
        row[1] = 2;
        assert_eq!(call(&row, 0), -1);
    }

    #[test]
    fn all_rows_are_checked_including_the_last_exclusion() {
        let mut rows = [0; WIDTH * LIMIT];
        for row in rows.chunks_exact_mut(WIDTH) {
            row.copy_from_slice(&[8, 3, 1, 1, 1, 2, 0, 3, 0, 0, 1, 1, 0, 0, 0, 0]);
        }
        assert_eq!(call(&rows, 2), 0);
        rows[WIDTH * 15 + 8] = 0x8000;
        assert_eq!(call(&rows, 2), Refusal::Withdrawal as i32);
        rows[WIDTH * 15 + 9] = 0x8000;
        assert_eq!(call(&rows, 2), 0);
        rows[WIDTH * 15 + 15] = 2;
        assert_eq!(call(&rows, 2), Refusal::DeviceOnly as i32);
    }
}
