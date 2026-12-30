use conest_core::authority::{Account, DeputyChange, DeviceEvidence, Projection, Roles};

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

/// All masks are 16-bit lanes, low lane first. Both groups use the
/// preceding signed projection's ordinals. No new IDs can be proposed.
/// Flags denote the owner account (bit 0) and multiple parents (bit 1).
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_deputy_change_v1(
    members_capable: i64,
    roles: i64,
    account: i64,
    next_members_actor: i64,
    next_roles: i64,
    pin_order: i64,
    flags: i64,
) -> i64 {
    if (members_capable | next_members_actor) >> 32 != 0
        || (roles | account | next_roles) >> 48 != 0
        || !(-1..=1).contains(&pin_order)
        || !(0..=3).contains(&flags)
    {
        return -1;
    }
    let members = members_capable as u16;
    if members == 0 || members & members.wrapping_add(1) != 0 {
        return -1;
    }
    let before = Projection {
        members,
        capable: (members_capable >> 16) as u16,
        owner: roles as u16,
        admins: (roles >> 16) as u16,
    };
    let account = Account {
        projected: account as u16,
        revoked: (account >> 16) as u16,
        excluded: (account >> 32) as u16,
    };
    let change = DeputyChange {
        members: next_members_actor as u16,
        actor: (next_members_actor >> 16) as u16,
        owner: next_roles as u16,
        admins: (next_roles >> 16) as u16,
        moderators: (next_roles >> 32) as u16,
        pin_order: pin_order.cmp(&0),
        owner_account: flags & 1 != 0,
        resolving: flags & 2 != 0,
    };
    i64::from(before.permits_deputy_change(account, (roles >> 32) as u16, change))
}

/// At most 16 live certificates. Three result masks select their current
/// identities, retained identities and pending owner decisions.
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_device_admission_v1(
    listed: i64,
    revoked: i64,
    excluded: i64,
    approved: i64,
    known: i64,
    matches: i64,
    flags: i64,
) -> i64 {
    if (listed | revoked | excluded | approved | known | matches) >> 16 != 0
        || !(0..=3).contains(&flags)
    {
        return -1;
    }
    DeviceEvidence {
        listed: listed as u16,
        revoked: revoked as u16,
        excluded: excluded as u16,
        approved: approved as u16,
        known: known as u16,
        matches: matches as u16,
    }
    .classify(flags & 1 != 0, flags & 2 != 0)
    .map_or(-1, |grant| {
        i64::from(grant.current)
            | (i64::from(grant.retained) << 16)
            | (i64::from(grant.pending) << 32)
    })
}

/// Device, account and encryption comparisons, signer pin and match,
/// endpoint pin, supplied endpoint and match. No identifiers cross the ABI.
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_recipient_identity_v1(flags: i32) -> i32 {
    use conest_core::authority::RecipientIdentity;
    if !(0..256).contains(&flags) || flags & 24 == 16 || flags & 128 != 0 && flags & 96 != 96 {
        return -1;
    }
    RecipientIdentity {
        same_device: flags & 1 != 0,
        same_account: flags & 2 != 0,
        same_encryption: flags & 4 != 0,
        pinned_signer_matches: (flags & 8 != 0).then_some(flags & 16 != 0),
        pinned_endpoint_matches: (flags & 96 == 96).then_some(flags & 128 != 0),
    }
    .allows() as i32
}

/// Flags denote the current head, departure, a known pin, matching pin,
/// a live grant and matching live keys. Actual keys stay outside the ABI.
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_recipient_v1(
    flags: i32,
    parents: i32,
    held: i32,
    matching: i32,
) -> i32 {
    use conest_core::authority::MembershipRecipient;
    if !(0..64).contains(&flags)
        || flags & 12 == 8
        || flags & 48 == 32
        || !(0..=16).contains(&parents)
        || (held | matching) >> 16 != 0
    {
        return -1;
    }
    MembershipRecipient {
        current: flags & 1 != 0,
        departed: flags & 2 != 0,
        pin_matches: (flags & 4 != 0).then_some(flags & 8 != 0),
        live_matches: (flags & 16 != 0).then_some(flags & 32 != 0),
        parents: parents as u8,
        held: held as u16,
        matching: matching as u16,
    }
    .allows()
    .map_or(-1, i32::from)
}

/// Bits 0..6 indicate pending, local, relayed, delivered, read, canceled,
/// failed. Return the best single bit and the eligible gateway bits at 8..14.
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_delivery_v1(states: i32) -> i32 {
    u8::try_from(states)
        .ok()
        .and_then(conest_core::authority::account_delivery)
        .map_or(-1, |result| {
            i32::from(result.best) | (i32::from(result.gateways) << 8)
        })
}

/// Return the accepted device count, zero for an unresolved fork or -1
/// for malformed evidence. Only a complete plan overwrites the scratch rows.
///
/// # Safety
/// Caller lends exclusive access to len initialized, aligned i64 values
/// until this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_merge_devices_v1(input: *mut i64, len: usize) -> i64 {
    use conest_core::authority::{DEVICE_MERGE_WORDS, merge_devices};
    if input.is_null() || !input.is_aligned() || !(2..=DEVICE_MERGE_WORDS).contains(&len) {
        return -1;
    }
    // SAFETY: the caller provides exclusive access to the bounded input.
    let words = unsafe { std::slice::from_raw_parts_mut(input, len) };
    merge_devices(words).map_or(-1, |count| count as i64)
}

#[test]
fn device_merge_ffi_refuses_oversized_scratch_and_writes_only_complete_plans() {
    let owner = 4 | (4 << 10) | (4 << 13);
    let promoted = 1 | (1 << 10) | (3 << 13);
    let mut input = [2, owner, promoted | (1 << 8)];
    let before = input;
    // SAFETY: invalid pointer/length pairs are rejected before dereference.
    unsafe {
        assert_eq!(conest_group_merge_devices_v1(std::ptr::null_mut(), 2), -1);
        assert_eq!(conest_group_merge_devices_v1(input.as_mut_ptr(), 258), -1);
        assert_eq!(conest_group_merge_devices_v1(input.as_mut_ptr(), 1), -1);
        assert_eq!(conest_group_merge_devices_v1(input.as_mut_ptr(), 3), 0);
        assert_eq!(input, before);
        input[2] = promoted;
        assert_eq!(conest_group_merge_devices_v1(input.as_mut_ptr(), 3), 2);
        assert_eq!(input, [2, 4, 3]);
    }
}

/// Plan one owner merge from verified membership heads. Return zero for
/// an unresolved conflict, -1 for malformed input and a positive plan
/// otherwise. Only ordinals, versions and masks cross the boundary.
///
/// # Safety
/// Caller provides a shared borrow of len initialized, aligned i64 values
/// until this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_merge_account_v1(input: *const i64, len: usize) -> i64 {
    use conest_core::authority::{ACCOUNT_MERGE_WORDS, merge_account};
    if input.is_null() || !input.is_aligned() || !(4..=ACCOUNT_MERGE_WORDS).contains(&len) {
        return -1;
    }
    // SAFETY: required by caller above, checked length is at most 49.
    let words = unsafe { std::slice::from_raw_parts(input, len) };
    merge_account(words).unwrap_or(-1)
}

#[test]
fn account_merge_ffi_rejects_bad_lengths_and_holds_conflicts() {
    let input = [16, 16, 0x10003, 0, 33, 0x10003, 0];
    // SAFETY: the invalid inputs are refused before reading any words.
    unsafe {
        assert_eq!(conest_group_merge_account_v1(std::ptr::null(), 4), -1);
        assert_eq!(conest_group_merge_account_v1(input.as_ptr(), 50), -1);
        assert_eq!(conest_group_merge_account_v1(input.as_ptr(), 5), -1);
        assert_eq!(conest_group_merge_account_v1(input.as_ptr(), 7), 0);
        let valid = [0, 16, 0x10003, 0, 33, 0x10003, 0];
        assert_eq!(
            conest_group_merge_account_v1(valid.as_ptr(), 7),
            34 | (3 << 24)
        );
    }
}

/// Select the latest authorized mutations per kind or actor and emoji.
/// A mask includes bits 0..31, with -1 reserved for invalid input.
///
/// # Safety
/// Caller provides a shared borrow of len initialized, aligned u32 values
/// until this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_mutations_v1(input: *const u32, len: usize) -> i64 {
    use conest_core::authority::{MUTATION_LIMIT, mutation_winners};
    if input.is_null() || !input.is_aligned() || !(1..=MUTATION_LIMIT).contains(&len) {
        return -1;
    }
    // SAFETY: required by caller above, checked length is at most 32.
    let words = unsafe { std::slice::from_raw_parts(input, len) };
    mutation_winners(words).map_or(-1, i64::from)
}

/// Return the requested inventory rows as a 32-bit mask or -1 on an
/// inconsistent cursor. No author or event identifiers cross the ABI.
///
/// # Safety
/// Caller provides a shared borrow of len initialized, aligned u64 values
/// until this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_inventory_v1(input: *const u64, len: usize) -> i64 {
    use conest_core::authority::{INVENTORY_LIMIT, inventory_requests};
    if input.is_null() || !input.is_aligned() || !(3..=3 + INVENTORY_LIMIT).contains(&len) {
        return -1;
    }
    // SAFETY: required by caller above, checked length is at most 35.
    let words = unsafe { std::slice::from_raw_parts(input, len) };
    inventory_requests(words).map_or(-1, i64::from)
}

/// Return 1 to request inventory, 0 when every announcement is covered,
/// and -1 for a malformed notice. Only 0 allows skipping catch-up.
///
/// # Safety
/// Caller provides a shared borrow of len initialized, aligned u64 values
/// until this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_notice_v1(input: *const u64, len: usize) -> i64 {
    use conest_core::authority::{NOTICE_LIMIT, notice_requires_pull};
    if input.is_null() || !input.is_aligned() || !(3..=3 * NOTICE_LIMIT).contains(&len) {
        return -1;
    }
    // SAFETY: required by caller above, checked length is at most 192.
    let words = unsafe { std::slice::from_raw_parts(input, len) };
    notice_requires_pull(words).map_or(-1, i64::from)
}

/// Dispatch a parked sibling envelope only for matching live membership.
#[unsafe(no_mangle)]
pub extern "C" fn conest_group_sibling_replay_v1(facts: u32) -> i32 {
    use conest_core::authority::{SiblingReplay, sibling_replay};
    if facts > 15 {
        return -1;
    }
    match sibling_replay(
        facts & 1 != 0,
        facts & 2 != 0,
        facts & 4 != 0,
        facts & 8 != 0,
    ) {
        SiblingReplay::Discard => 0,
        SiblingReplay::Park => 1,
        SiblingReplay::Wait => 2,
        SiblingReplay::Dispatch => 3,
    }
}

/// Replace the input prefix with retained envelope ordinals, oldest first.
/// Returns a count, or -1 without mutation for an invalid frame.
///
/// # Safety
/// Caller lends exclusive access to `len` aligned, initialized u32 values
/// through this call. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_pending_envelopes_v1(input: *mut u32, len: usize) -> i32 {
    use conest_core::authority::{PENDING_LIMIT, pending_envelopes};
    if input.is_null() || !input.is_aligned() || !(1..=PENDING_LIMIT).contains(&len) {
        return -1;
    }
    // SAFETY: the caller lends exactly this initialized mutable slice.
    let words = unsafe { std::slice::from_raw_parts_mut(input, len) };
    let Some(rows) = pending_envelopes(words) else {
        return -1;
    };
    words[..rows.len()].copy_from_slice(&rows);
    rows.len() as i32
}

/// An ordinal DAG with no profile data. -1 rejects a malformed graph.
///
/// # Safety
/// The caller lends exactly `len` initialized, aligned u32 values until
/// this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_resolution_v1(input: *const u32, len: usize) -> i32 {
    use conest_core::authority::{RESOLUTION_WORDS, resolution};
    if input.is_null() || !input.is_aligned() || !(5..=RESOLUTION_WORDS).contains(&len) {
        return -1;
    }
    // SAFETY: the caller supplies the initialized slice and length above.
    resolution(unsafe { std::slice::from_raw_parts(input, len) }).map_or(-1, |id| id as i32)
}

/// Return the one-bit-per-head effective branch mask, or -1 on invalid input.
///
/// # Safety
/// The caller lends exactly `len` initialized, aligned u32 values until
/// this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_effective_heads_v1(input: *const u32, len: usize) -> i32 {
    use conest_core::authority::{RESOLUTION_WORDS, effective_heads};
    if input.is_null() || !input.is_aligned() || !(5..=RESOLUTION_WORDS).contains(&len) {
        return -1;
    }
    // SAFETY: the caller supplies the initialized slice and length above.
    effective_heads(unsafe { std::slice::from_raw_parts(input, len) })
        .map_or(-1, |mask| mask as i32)
}

/// Return the mask of missing device checkpoints, or -1 on invalid input.
///
/// # Safety
/// Caller lends exactly `len` initialized, aligned u32 values until this
/// call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_missing_checkpoints_v1(input: *const u32, len: usize) -> i32 {
    use conest_core::authority::{CHECKPOINT_WORDS, missing_checkpoints};
    if input.is_null() || !input.is_aligned() || !(5..=CHECKPOINT_WORDS).contains(&len) {
        return -1;
    }
    // SAFETY: the caller supplies the initialized slice described above.
    let words = unsafe { std::slice::from_raw_parts(input, len) };
    missing_checkpoints(words).map_or(-1, |bits| bits as i32)
}

/// Replace the input prefix with one phase per signed record, or return
/// -1 without mutation for an invalid graph.
///
/// # Safety
/// The caller lends exclusive access to exactly `len` initialized, aligned
/// u32 values until this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_epoch_v1(input: *mut u32, len: usize) -> i32 {
    use conest_core::authority::{RESOLUTION_WORDS, membership_epoch};
    if input.is_null() || !input.is_aligned() || !(3..=RESOLUTION_WORDS).contains(&len) {
        return -1;
    }
    // SAFETY: the caller supplies the initialized mutable slice described above.
    let words = unsafe { std::slice::from_raw_parts_mut(input, len) };
    let Some(rows) = membership_epoch(words) else {
        return -1;
    };
    words[..rows.len()].copy_from_slice(&rows);
    rows.len() as i32
}

/// Replace the input prefix with the surviving zero-based head ordinals.
/// Returns the number of survivors, or -1 without mutation for invalid input.
///
/// # Safety
/// The caller lends exclusive access to exactly `len` initialized, aligned
/// u32 values until this call returns. No reference is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_group_effective_rows_v1(input: *mut u32, len: usize) -> i32 {
    use conest_core::authority::{RESOLUTION_WORDS, effective_rows};
    if input.is_null() || !input.is_aligned() || !(5..=RESOLUTION_WORDS).contains(&len) {
        return -1;
    }
    // SAFETY: the caller supplies the initialized mutable slice described above.
    let words = unsafe { std::slice::from_raw_parts_mut(input, len) };
    let Some(rows) = effective_rows(words) else {
        return -1;
    };
    words[..rows.len()].copy_from_slice(&rows);
    rows.len() as i32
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
    use super::conest_group_device_admission_v1 as admit;

    #[test]
    fn recipient_pins_distinguish_omissions_from_conflicting_endpoints() {
        let allow = super::conest_group_recipient_identity_v1;
        for flags in -1..=256 {
            let expected = match (flags & 24, flags & 224) {
                _ if !(0..=255).contains(&flags) => -1,
                (16, _) | (_, 128 | 160 | 192) => -1,
                (8, _) | (_, 96) => 0,
                _ => i32::from(flags & 7 == 7),
            };
            assert_eq!(allow(flags), expected, "flags={flags}");
        }
    }

    #[test]
    fn membership_recipients_need_an_exact_live_grant_or_departure_witness() {
        let allow = super::conest_group_recipient_v1;
        for flags in 0..128 {
            for parents in [0, 1, 2, 16] {
                for held in [0, 1, 2, 3, 0x8001, 0xffff] {
                    for matching in [0, 1, 2, 3, 0x8001, 0xffff] {
                        let grant = allow(flags, parents, held, matching);
                        let expected = match flags {
                            49 | 61 => parents == 0 && held == 0 && matching == 0,
                            2 | 3 | 14 | 15 => {
                                held != 0 && held == matching && held < (1 << parents)
                            }
                            _ => false,
                        };
                        assert_eq!(grant == 1, expected);
                    }
                }
            }
        }
        for bad in [-1, 17, i32::MAX] {
            assert_eq!(allow(2, bad, 1, 1), -1);
        }
        for mask in [-1, 65536, i32::MAX] {
            assert_eq!(allow(2, 16, mask, mask), -1);
        }
        assert_eq!(allow(2, 2, 1, 2), -1);
        assert_eq!(allow(15, 2, 3, 2), 0);
    }

    #[test]
    fn delivery_rejects_unknown_states_and_preserves_receipt_classes() {
        use super::conest_group_delivery_v1 as select;
        for bad in [-1, 128, 255, 257, i32::MAX] {
            assert_eq!(select(bad), -1);
        }
        assert_eq!(select(0), 0);
        assert_eq!(select(1 | 2 | 4 | 64), 4 | (7 << 8));
        assert_eq!(select(1 | 8 | 32), 8 | (8 << 8));
        assert_eq!(select(32 | 64), 64);
    }

    #[test]
    fn sibling_replay_reports_park_wait_and_dispatch_separately() {
        let plan = super::conest_group_sibling_replay_v1;
        assert_eq!(plan(4), 1);
        assert_eq!(plan(13), 2);
        assert_eq!(plan(5), 3);
        assert_eq!(plan(7), 0);
        assert_eq!(plan(21), -1);
    }

    #[test]
    fn pending_rejects_invalid_frames_without_writing() {
        use super::conest_group_pending_envelopes_v1 as select;
        let mut words = [0, 65536, 65536];
        // SAFETY: all inputs address the same exclusively held array.
        unsafe {
            assert_eq!(select(words.as_mut_ptr(), words.len()), -1);
            assert_eq!(words, [0, 65536, 65536]);
            words[0] = 1;
            assert_eq!(select(words.as_mut_ptr(), words.len()), 2);
            assert_eq!(words, [1, 2, 65536]);
        }
    }

    #[test]
    fn mutation_mask_keeps_bit_31_and_rejects_bad_ordinals() {
        use super::conest_group_mutations_v1 as select;
        let mut words = [0x83; 32];
        unsafe {
            assert_eq!(select(words.as_ptr(), 32), 1_i64 << 31);
            assert_eq!(select(std::ptr::null(), 3), -1);
            assert_eq!(select(words.as_ptr(), 33), -1);
            words[0] = 0x183;
            assert_eq!(select(words.as_ptr(), 32), -1);
        }
    }

    #[test]
    fn notice_requires_every_reported_sequence() {
        use super::conest_group_notice_v1 as notice;
        let words = [3, 6, 6, 4, 8, 9];
        // SAFETY: initialized array prefix, null is rejected before use.
        unsafe {
            assert_eq!(notice(words.as_ptr(), 3), 0);
            assert_eq!(notice(words.as_ptr(), 4), -1);
            assert_eq!(notice(words.as_ptr(), 6), 1);
            assert_eq!(notice(std::ptr::null(), 3), -1);
        }
    }

    #[test]
    fn inventory_returns_the_high_bit_without_changing_cursors() {
        use super::conest_group_inventory_v1 as select;
        let mut words = [0; 35];
        for i in 1..=32 {
            words[i + 2] = (1 << 53) + i as u64;
        }
        words[2] = (1 << 31) - 1;
        // SAFETY: valid arrays are fully initialized, invalid lengths and
        // null pointers return before slice construction.
        unsafe {
            assert_eq!(select(words.as_ptr(), 35), 1 << 31);
            assert_eq!(select(words.as_ptr(), 36), -1);
            assert_eq!(select(std::ptr::null(), 3), -1);
            words[1] = words[33];
            assert_eq!(select(words.as_ptr(), 35), -1);
        }
    }

    #[test]
    fn checkpoint_mask_keeps_all_31_device_bits() {
        use super::conest_group_missing_checkpoints_v1;
        let words = [2, 1, i32::MAX as u32, 0, 0, 0, 0, 1, 0];
        let call = |len| unsafe { conest_group_missing_checkpoints_v1(words.as_ptr(), len) };
        assert_eq!(call(9), i32::MAX);
        assert_eq!(call(8), -1);
        assert_eq!(
            unsafe { conest_group_missing_checkpoints_v1(std::ptr::null(), 5) },
            -1
        );
    }

    #[test]
    fn epoch_rejects_truncation_before_writing() {
        let mut words = [4, 1, 0, 1, 0, 65, 1, 1, 2];
        let before = words;
        // SAFETY: the two prefixes are within the exclusively held array.
        unsafe {
            assert_eq!(super::conest_group_epoch_v1(words.as_mut_ptr(), 8), -1);
            assert_eq!(words, before);
            assert_eq!(super::conest_group_epoch_v1(words.as_mut_ptr(), 9), 4);
        }
        assert_eq!(words[..4], [0, 1, 2, 3]);
        assert_eq!(words[4..], before[4..]);
    }

    #[test]
    fn effective_rows_only_replace_the_prefix_after_validation() {
        let mut words = [4, 2, 97, 1, 33, 1, 1, 0, 0];
        let before = words;
        // SAFETY: both lengths fit the initialized local array.
        unsafe {
            assert_eq!(
                super::conest_group_effective_rows_v1(words.as_mut_ptr(), 8),
                -1
            );
            assert_eq!(words, before);
            assert_eq!(
                super::conest_group_effective_rows_v1(words.as_mut_ptr(), 9),
                1
            );
            assert_eq!(words[0], 2);
            assert_eq!(words[1..], before[1..]);
        }
    }

    #[test]
    fn device_admission_keeps_all_sixteen_positions_and_rejects_bad_flags() {
        assert_eq!(admit(65535, 2, 4, 1, 0, 0, 1), 1 | (65528 << 32));
        assert_eq!(admit(65535, 2, 4, 1, 32769, 1, 0), 1 | (32768 << 16));
        assert_eq!(admit(65535, 2, 4, 1, 32769, 1, 2), 0);
        assert_eq!(admit(65535, 2, 4, 1, 32769, 1, 4), -1);
        assert_eq!(admit(65535, 2, 4, 1, -1, 1, 0), -1);
        assert_eq!(admit(65536, 2, 4, 1, 0, 1, 0), -1);
        assert_eq!(admit(1, 0, 0, 0, 0, 1, 0), -1);
    }
    use super::conest_group_deputy_change_v1 as change;
    use super::conest_group_deputy_v1 as elect;

    #[test]
    fn deputy_commands_distinguish_malformed_masks_from_denied_transitions() {
        let all = 0xffff_ffff;
        let old = (0x8000 << 32) | (4 << 16) | 1;
        let new = (0x8000 << 32) | 4;
        let account = (1 << 16) | 5;
        let proposal = (4 << 16) | 0xfffe;
        assert_eq!(change(all, old, account, proposal, new, 0, 3), 1);
        assert_eq!(change(all, old, account, proposal, new, -1, 3), 0);
        assert_eq!(change(all, old, account, proposal, new, 0, 2), 0);
        assert_eq!(change(all, old, account, proposal, new, 0, 4), -1);
        assert_eq!(change(all, old, account, proposal, new, -2, 1), -1);
        assert_eq!(change(all, old, account, proposal, new | 1 << 48, 0, 3), -1);
        assert_eq!(change(all, old, account, -1, new, 0, 3), -1);
        assert_eq!(change(all ^ 1, old, account, proposal, new, 0, 3), -1);
    }

    #[test]
    fn resolution_abi_rejects_invalid_lengths_and_null() {
        let words = [3_u32, 2, 33, 0, 33, 0, 0];
        // SAFETY: valid slice and prefixes. A null pointer is rejected
        // before any borrow.
        unsafe {
            assert_eq!(
                super::conest_group_resolution_v1(words.as_ptr(), words.len()),
                1
            );
            assert_eq!(
                super::conest_group_resolution_v1(words.as_ptr(), words.len() - 1),
                -1
            );
            assert_eq!(super::conest_group_resolution_v1(std::ptr::null(), 7), -1);
        }
    }

    #[test]
    fn effective_heads_abi_preserves_mask_order() {
        use super::conest_group_effective_heads_v1 as heads;
        let words = [3_u32, 2, 97, 0, 33, 0, 0];
        // SAFETY: valid slice and prefix. Null is rejected before use.
        unsafe {
            assert_eq!(heads(words.as_ptr(), words.len()), 2);
            assert_eq!(heads(words.as_ptr(), words.len() - 1), -1);
            assert_eq!(heads(std::ptr::null(), 7), -1);
        }
    }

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
