use conest_core::authority::{Account, Projection, Roles};

/// One leaf call per attempted deputy change. Device masks are 16 bits.
/// -1 means malformed input, 0 means no authority. A grant carries the
/// one-hot signer, removal mask (bits 16..31) and handoff flag (bit 32).
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_deputy_v1(
    count: i64,
    capable: i64,
    owner: i64,
    admins: i64,
    projected: i64,
    revoked: i64,
    excluded: i64,
) -> i64 {
    if !(1..=16).contains(&count)
        || (capable | owner | admins | projected | revoked | excluded) >> count != 0
        || owner.count_ones() != 1
        || owner & admins != 0
    {
        return -1;
    }
    let group = Projection {
        members: ((1u32 << count) - 1) as u16,
        capable: capable as u16,
        owner: owner as u16,
        admins: admins as u16,
    };
    let account = Account {
        projected: projected as u16,
        revoked: revoked as u16,
        excluded: excluded as u16,
    };
    group.deputy(account).map_or(0, |grant| {
        i64::from(grant.signer)
            | (i64::from(grant.removed) << 16)
            | (i64::from(grant.handoff) << 32)
    })
}

/// All active roles of both signed groups fit in 32 positions. A single
/// bounded command covers all additions, removals and retained roles.
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_admin_v1(
    actor: i64,
    admins: i64,
    moderators: i64,
    next_admins: i64,
    next_moderators: i64,
    next_members: i64,
    policy_changed: i64,
) -> i64 {
    if (actor | admins | moderators | next_admins | next_moderators | next_members) >> 32 != 0
        || actor.count_ones() != 1
        || !(0..=1).contains(&policy_changed)
        || (admins | moderators).count_ones() > 16
        || next_members.count_ones() > 16
        || admins & moderators != 0
        || next_admins & next_moderators != 0
        || (next_admins | next_moderators) & !next_members != 0
    {
        return -1;
    }
    let before = Roles {
        admins: admins as u32,
        moderators: moderators as u32,
    };
    let next = Roles {
        admins: next_admins as u32,
        moderators: next_moderators as u32,
    };
    i64::from(before.permits_admin_update(
        actor as u32,
        next,
        next_members as u32,
        policy_changed != 0,
    ))
}

#[cfg(test)]
mod tests {
    use super::conest_group_admin_v1 as edit;
    use super::conest_group_deputy_v1 as elect;

    #[test]
    fn role_masks_keep_their_full_width_and_reject_malformed_commands() {
        let high = 1 << 31;
        assert_eq!(edit(high, high, 1, high, 0, high | 2, 0), 1);
        assert_eq!(edit(high, high, 1, high, 0, high | 3, 0), 0);
        assert_eq!(edit(2, 2, 1, 2, 1, 3, 1), 0);
        assert_eq!(edit(2, 2, 1, 2, 1, 3, 2), -1);
        assert_eq!(edit(2, 2, 2, 2, 1, 3, 0), -1);
        assert_eq!(edit(2, 2, 0, 2, 1, 2, 0), -1);
        assert_eq!(edit(1 << 32, 2, 1, 2, 1, 3, 0), -1);
    }

    #[test]
    fn rejects_invalid_masks_distinctly_from_legitimate_refusal() {
        assert_eq!(elect(0, 0, 0, 0, 0, 0, 0), -1);
        assert_eq!(elect(17, 15, 1, 0, 4, 4, 0), -1);
        assert_eq!(elect(4, -1, 1, 0, 4, 4, 0), -1);
        assert_eq!(elect(4, 15, 3, 0, 4, 4, 0), -1);
        assert_eq!(elect(4, 15, 1, 1, 4, 4, 0), -1);
        assert_eq!(elect(4, 15, 1, 0, 4, 4, 16), -1);
        assert_eq!(elect(4, 7, 1, 0, 6, 4, 0), 0);
        assert_eq!(elect(4, 15, 1, 0, 6, 4, 0), 2 | (4 << 16));
        assert_eq!(
            elect(16, 65535, 32768, 4, 32772, 32768, 0),
            4 | (32768 << 16) | (1 << 32)
        );
    }
}
