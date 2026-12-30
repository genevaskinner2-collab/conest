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

/// Certificate ordinals in one verified account list. Message routing
/// can follow newer verified evidence than the signed projection. This
/// decision is local and never changes the signed membership record.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct DeviceEvidence {
    pub listed: u16,
    pub revoked: u16,
    pub excluded: u16,
    pub approved: u16,
    pub known: u16,
    pub matches: u16,
}

#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct DeviceAdmission {
    pub current: u16,
    pub retained: u16,
    pub pending: u16,
}

impl DeviceEvidence {
    pub fn classify(self, confirm: bool, compromised: bool) -> Option<DeviceAdmission> {
        if (self.revoked | self.excluded | self.approved | self.known) & !self.listed != 0
            || self.matches & !self.known != 0
        {
            return None;
        }
        if compromised {
            return Some(DeviceAdmission::default());
        }
        let eligible = self.listed & !(self.revoked | self.excluded);
        Some(if confirm {
            // Approved devices still require an exact live-to-pin match
            // in the resolver. A pending ID cannot inherit approval.
            DeviceAdmission {
                current: eligible & self.approved,
                retained: 0,
                pending: eligible & !self.approved,
            }
        } else {
            // A newer list controls presence, never replacement of a
            // previously admitted identity or its trusted route hints.
            DeviceAdmission {
                current: eligible & self.matches,
                retained: eligible & self.known & !self.matches,
                pending: 0,
            }
        })
    }
}

/// A roster may predate signing keys or transport identity fields.
/// A pinned signer is mandatory. An omitted transport endpoint cannot
/// direct a message elsewhere, but two known endpoints must agree.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RecipientIdentity {
    pub same_device: bool,
    pub same_account: bool,
    pub same_encryption: bool,
    pub pinned_signer_matches: Option<bool>,
    pub pinned_endpoint_matches: Option<bool>,
}

impl RecipientIdentity {
    pub fn allows(self) -> bool {
        self.same_device
            && self.same_account
            && self.same_encryption
            && self.pinned_signer_matches != Some(false)
            && self.pinned_endpoint_matches != Some(false)
    }
}

/// A present member needs a live grant on the current signed roster. A
/// former member can receive the exact removal, never every later roster
/// that also lists them among removed devices. Parent bits follow the
/// direct signed parents. All witnesses must agree on the recipient.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MembershipRecipient {
    pub current: bool,
    pub departed: bool,
    pub pin_matches: Option<bool>,
    pub live_matches: Option<bool>,
    pub parents: u8,
    pub held: u16,
    pub matching: u16,
}

impl MembershipRecipient {
    pub fn allows(self) -> Option<bool> {
        if self.parents > 16
            || u32::from(self.held) >> self.parents != 0
            || self.matching & !self.held != 0
            || !self.departed && self.parents != 0
            || self.departed && self.live_matches.is_some()
        {
            return None;
        }
        if self.pin_matches == Some(false) {
            return Some(false);
        }
        Some(if self.departed {
            self.held != 0 && self.held == self.matching
        } else {
            self.current && self.live_matches == Some(true)
        })
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct AccountDelivery {
    pub best: u8,
    pub gateways: u8,
}

/// Reduce the distinct receipt states of one member account. For display,
/// include every original recipient. For slow-route election, include only
/// original recipients still active at the time of this send attempt.
pub fn account_delivery(states: u8) -> Option<AccountDelivery> {
    const PENDING: u8 = 1;
    const LOCAL: u8 = 2;
    const RELAYED: u8 = 4;
    const DELIVERED: u8 = 8;
    const READ: u8 = 16;
    const CANCELED: u8 = 32;
    const FAILED: u8 = 64;
    if states & 128 != 0 {
        return None;
    }
    let best = [READ, DELIVERED, RELAYED, LOCAL, PENDING, FAILED, CANCELED]
        .into_iter()
        .find(|bit| states & bit != 0)
        .unwrap_or(0);
    // Within the grace period a confirmed copy can pass the text on.
    // Otherwise elect by route quality among the remaining live offers.
    let confirmed = states & (DELIVERED | READ);
    let gateways = if confirmed != 0 {
        confirmed
    } else {
        states & (PENDING | LOCAL | RELAYED)
    };
    Some(AccountDelivery { best, gateways })
}

/// One verified account as seen by up to sixteen competing membership
/// heads. The caller orders heads by descending Lamport time, then record
/// id. Device ordinals are local to each head's list; decisions from all
/// heads are mapped onto each list before choosing a pin.
pub const ACCOUNT_MERGE_WORDS: usize = 1 + 3 * 16;

/// Return zero to leave a conflict for the owner, or a one-based list
/// index, account role (bits 5..6), approvals (8..23) and devices eligible
/// to stay projected (24..39). Malformed evidence is never a decision.
pub fn merge_account(input: &[i64]) -> Option<i64> {
    let (&policy, body) = input.split_first()?;
    let (rows, extra) = body.as_chunks::<3>();
    let prior = policy & 7; // 4 when the common ancestor did not hold it.
    let mode = (policy >> 3) & 3; // off, retained, newly enabled.
    let compromised = policy & 32 != 0;
    let exclusions = policy >> 6;
    if !(4..=ACCOUNT_MERGE_WORDS).contains(&input.len())
        || !extra.is_empty()
        || !(0..=256).contains(&exclusions)
        || prior > 4
        || mode > 2
    {
        return None;
    }

    let mut unresolved = exclusions > 16;
    let mut role = prior;
    let mut newest = 0;
    let mut selected = 0;
    for (index, row) in rows.iter().enumerate() {
        let version = row[0] >> 4;
        let listed = row[1] & 0xffff;
        let approved = row[1] >> 16;
        let excluded = row[2] & 0xffff;
        let revoked = row[2] >> 16;
        if !(1..=1 << 30).contains(&version)
            || listed & (listed + 1) != 0
            || (approved | excluded | revoked) & !listed != 0
            || i64::from(excluded.count_ones()) > exclusions
        {
            return None;
        }
        // Distinct keys or admission epochs cannot authorize one another.
        unresolved |= row[0] & 12 != 0;
        if role == prior {
            role = row[0] & 3;
        }
        if version > newest {
            selected = index;
            newest = version;
        }
    }
    let chosen = &rows[selected];
    let listed = chosen[1] & 0xffff;
    let excluded = chosen[2] & 0xffff;
    let revoked = chosen[2] >> 16;
    let present = listed & !(excluded | revoked);
    // A concurrent role edit can still carry the old approvals after
    // confirmation is disabled. They are illegal in a non-confirming group.
    let approved = if mode == 0 {
        0
    } else {
        (chosen[1] >> 16) & !excluded
    };
    if unresolved || (mode == 2 && approved != present) {
        // Never invent an approval for a sibling added on another branch.
        return Some(0);
    }
    let eligible = if compromised {
        0
    } else if mode == 0 {
        present
    } else {
        present & approved
    };
    Some((selected as i64 + 1) | (role << 5) | (approved << 8) | (eligible << 24))
}

/// One header and one row per device, with at most fifteen different
/// non-owners on each of the sixteen branches and their common ancestor.
pub const DEVICE_MERGE_WORDS: usize = 1 + 1 + 15 * 17;

/// The caller orders unique device rows by ancestor then newest addition.
/// A role is absent (0), member (1), moderator (2), admin (3) or owner (4).
/// Each row packs the ancestor and merged account role, removal, identity
/// and grant conflicts, account capability, then one role per sorted head.
/// On success return the selected size and replace rows with roles. A
/// conflict returns zero without publishing any part of the roster.
pub fn merge_devices(words: &mut [i64]) -> Option<usize> {
    const DENIED: i64 = 5;
    const REMOVED: i64 = 1 << 6;
    const IDENTITY_CONFLICT: i64 = 1 << 7;
    const GRANT_CONFLICT: i64 = 1 << 8;
    const CAPABLE: i64 = 1 << 9;
    if !(2..=DEVICE_MERGE_WORDS).contains(&words.len()) {
        return None;
    }
    let (header, rows) = words.split_first_mut()?;
    let heads = (*header & 31) as usize;
    let accounts = *header & 32 != 0;
    if *header >> 6 != 0 || !(2..=16).contains(&heads) || rows.len() > 1 + 15 * (heads + 1) {
        return None;
    }
    let mut sizes = [0_usize; 17];
    let mut output = [0_u8; DEVICE_MERGE_WORDS - 1];
    let mut count = 0;
    let mut conflict = false;
    for (index, &word) in rows.iter().enumerate() {
        let prior = word & 7;
        let account = (word >> 3) & 7;
        if word >> (10 + 3 * heads) != 0
            || prior > 4
            || (prior == 4) != (index == 0)
            || account > DENIED
            || (!accounts && account != 0 && account != DENIED)
        {
            return None;
        }
        let mut drop = account == DENIED || word & REMOVED != 0;
        let mut role = prior;
        let mut seen = 0_u8;
        sizes[0] += usize::from(prior != 0);
        for (i, size) in sizes[1..=heads].iter_mut().enumerate() {
            let next = (word >> (10 + 3 * i)) & 7;
            if next > 4 || (next == 4) != (index == 0) {
                return None;
            }
            if next == 0 {
                // A missing incumbent was removed on this branch. An
                // addition can be absent on all but its introducing branch.
                drop |= prior != 0;
                continue;
            }
            *size += 1;
            seen |= 1 << next;
            if role == prior {
                role = next;
            }
        }
        if seen == 0 && prior == 0 {
            return None;
        }
        if drop || count == 16 {
            conflict |= index == 0;
            continue;
        }
        if account != 0 {
            role = account;
        }
        // An old grant's role edit must not follow a new admission. For
        // projected devices the merged account grant determines the role.
        conflict |= word & IDENTITY_CONFLICT != 0
            || (account == 0 && word & GRANT_CONFLICT != 0 && !seen.is_power_of_two())
            || (accounts && role >= 3 && word & CAPABLE == 0)
            || (role == 4) != (index == 0);
        output[index] = role as u8;
        count += 1;
    }
    if sizes[..=heads].iter().any(|&size| size > 16) {
        return None;
    }
    if conflict {
        return Some(0);
    }
    for (row, role) in rows.iter_mut().zip(output) {
        *row = i64::from(role);
    }
    Some(count)
}

/// One page of already verified, visible mutations for the same target.
/// Order is ascending (lamport, device, sequence, event). Keep the last
/// eligible edit and deletion independently, so a later edit cannot undo
/// a tombstone. A reaction replaces only the same actor and emoji.
pub const MUTATION_LIMIT: usize = 32;

pub fn mutation_winners(words: &[u32]) -> Option<u32> {
    if !(1..=MUTATION_LIMIT).contains(&words.len()) {
        return None;
    }
    const SAME_ACCOUNT: u32 = 1 << 2;
    const SAME_DEVICE: u32 = 1 << 3;
    const SAME_SIGNER: u32 = 1 << 4;
    const MEMBER_ACCOUNT: u32 = 1 << 5;
    const LATER_SEQUENCE: u32 = 1 << 6;
    const LATER_CLOCK: u32 = 1 << 7;
    const DEVICE: u32 = SAME_DEVICE | SAME_SIGNER | LATER_SEQUENCE;
    let mut reactions = 0_u32;
    let mut kinds = 0_u32;
    let mut selected = 0_u32;
    for (i, &word) in words.iter().enumerate().rev() {
        let kind = word & 3;
        let actor_emoji = word >> 8;
        if kind == 0 || actor_emoji as usize > i || (kind != 3 && actor_emoji != 0) {
            return None;
        }
        if word & LATER_CLOCK == 0 {
            continue;
        }
        if kind == 3 {
            let bit = 1_u32 << actor_emoji;
            if reactions & bit != 0 {
                continue;
            }
            reactions |= bit;
        } else {
            // A sibling has its own sequence. Only an account anchored
            // in the named record allows a sibling to act as the author.
            if kinds & kind != 0
                || word & SAME_ACCOUNT == 0
                || (word & MEMBER_ACCOUNT == 0 && word & DEVICE != DEVICE)
            {
                continue;
            }
            kinds |= kind;
        }
        selected |= 1_u32 << i;
    }
    Some(selected)
}

/// One history exchange advertises at most 32 events. The first three
/// words carry the previous cursor, continuation, and already durable mask.
/// Remaining words pack a one-based local author ordinal and the 53-bit
/// sequence. Zero is reserved for an absent cursor. Gaps are normal when
/// membership filters hide events or an author starts on another device.
pub const INVENTORY_LIMIT: usize = 32;

pub fn inventory_requests(words: &[u64]) -> Option<u32> {
    let [start, next, retained, rows @ ..] = words else {
        return None;
    };
    if rows.len() > INVENTORY_LIMIT || retained >> rows.len() != 0 {
        return None;
    }
    const SEQUENCE: u64 = (1 << 53) - 1;
    let valid = |word: u64| (1..=rows.len() as u64 + 2).contains(&(word >> 53));
    if (*start != 0 && !valid(*start)) || (*next != 0 && (!valid(*next) || next <= start)) {
        return None;
    }
    let mut previous = *start;
    for &row in rows {
        if row <= previous || row & SEQUENCE == 0 || !valid(row) {
            return None;
        }
        previous = row;
    }
    if *next != 0 && *next < previous {
        return None;
    }
    let advertised = (1_u64 << rows.len()) - 1;
    Some((advertised & !retained) as u32)
}

/// One row per author: first locally retained sequence, last consecutive
/// sequence from that starting point, and the advertised sequence.
/// An admission can legitimately start after 1, but a later isolated row
/// cannot stand for a missing event inside the retained interval.
pub const NOTICE_LIMIT: usize = 64;

pub fn notice_requires_pull(words: &[u64]) -> Option<bool> {
    const MAX: u64 = (1 << 53) - 1;
    let (rows, rest) = words.as_chunks::<3>();
    if !rest.is_empty() || !(1..=NOTICE_LIMIT).contains(&rows.len()) {
        return None;
    }
    let mut needed = false;
    for &[first, through, advertised] in rows {
        if first > through
            || through > MAX
            || (first == 0 && through != 0)
            || !(1..=MAX).contains(&advertised)
        {
            return None;
        }
        needed |= !(first..=through).contains(&advertised);
    }
    Some(needed)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SiblingReplay {
    Discard,
    Park,
    Wait,
    Dispatch,
}

/// A membership update can make a parked envelope eligible but never
/// grants a second simultaneous publication of the same message.
pub fn sibling_replay(member: bool, removed: bool, aligned: bool, busy: bool) -> SiblingReplay {
    if removed || !aligned {
        SiblingReplay::Discard
    } else if !member {
        SiblingReplay::Park
    } else if busy {
        SiblingReplay::Wait
    } else {
        SiblingReplay::Dispatch
    }
}

/// One ordinal and the encoded byte length fit in a single word.
/// Neither identities nor envelope content enter this command.
pub const PENDING_LIMIT: usize = 1 << 15;

/// Enforce the newest contiguous suffix for each group first, then the
/// global byte cap. An older short row cannot jump a rejected larger row.
pub fn pending_envelopes(input: &[u32]) -> Option<Vec<u32>> {
    if input.is_empty() || input.len() > PENDING_LIMIT {
        return None;
    }
    let mut groups = vec![(0_u32, 0_u32); input.len()];
    let mut remaining = 512 * 1024;
    let mut retained = Vec::new();
    for (index, &word) in input.iter().enumerate().rev() {
        let group = (word >> 17) as usize;
        let size = word & 0x1ffff;
        if group > index || !(1..=64 * 1024).contains(&size) {
            return None;
        }
        let (count, bytes) = &mut groups[group];
        if *count >= 32 || *bytes + size > 128 * 1024 {
            *count = 32;
            continue;
        }
        if size > remaining {
            remaining = 0;
            continue;
        }
        *count += 1;
        *bytes += size;
        remaining -= size;
        retained.push(index as u32);
    }
    retained.reverse();
    Some(retained)
}

/// One command covers up to 65,536 membership records. Larger histories
/// stay on the compatible unbounded resolver in the caller.
pub const RESOLUTION_LIMIT: usize = 1 << 16;
pub const RESOLUTION_WORDS: usize = 2 + RESOLUTION_LIMIT * 17;

/// Find the unique maximal common ancestor of up to sixteen signed heads.
/// Records are numbered in verified import order (parents always precede
/// children), with rows stored newest first. Each row is the number of
/// direct parents, bit 5 if a selected head, then the parent ordinals.
/// Returns 0 for ambiguous authority and a one-based ordinal otherwise.
/// Malformed graphs fail closed. No identity data enters this traversal.
pub fn resolution(input: &[u32]) -> Option<u32> {
    walk(input, false)
}

/// Return the surviving head mask in newest-first ordinal order. Bit 6
/// marks a record authored by a revoked device. Only records exclusive to
/// a proper subset of heads can disqualify a branch. If every branch is
/// disqualified, retain the conflict instead of choosing one arbitrarily.
pub fn effective_heads(input: &[u32]) -> Option<u32> {
    walk(input, true)
}

fn read_row(id: usize, tail: &[u32], filter: bool) -> Option<(u32, &[u32], &[u32])> {
    let (&header, rest) = tail.split_first()?;
    let degree = (header & 31) as usize;
    if header > (if filter { 127 } else { 63 })
        || degree > 16
        || (degree == 0) != (id == 0)
        || rest.len() < degree
    {
        return None;
    }
    let (parents, next) = rest.split_at(degree);
    for (index, &parent) in parents.iter().enumerate() {
        if parent as usize >= id || parents[..index].contains(&parent) {
            return None;
        }
    }
    Some((header, parents, next))
}

pub const CHECKPOINT_WORDS: usize = 2 + RESOLUTION_LIMIT * 19;

/// The owner may supply a missing cutoff only for a removal after which
/// that device stayed absent on *all* paths to the signed head. A later
/// checkpoint on any of those paths already supplies the needed evidence.
/// A concurrent branch outside the head's ancestry has no bearing on it.
///
/// Input: count, head ordinal, then active and checkpoint masks followed
/// by each record's parent count and ordinals. Bit 31 is traversal state.
pub fn missing_checkpoints(input: &[u32]) -> Option<u32> {
    const REACHED: u32 = 1 << 31;
    let (&count, tail) = input.split_first()?;
    let (&head, mut tail) = tail.split_first()?;
    let count = count as usize;
    if !(1..=RESOLUTION_LIMIT).contains(&count)
        || head as usize >= count
        || tail.len() < count * 3
        || input.len() > CHECKPOINT_WORDS
    {
        return None;
    }
    let mut rows = Vec::with_capacity(count);
    for id in 0..count {
        let (&active, rest) = tail.split_first()?;
        let (&checkpoint, rest) = rest.split_first()?;
        let (degree, parents, next) = read_row(id, rest, false)?;
        if degree > 16 || (active | checkpoint) & REACHED != 0 {
            return None;
        }
        rows.push((active, checkpoint, parents));
        tail = next;
    }
    if !tail.is_empty() {
        return None;
    }
    let mut missing = 0;
    let mut covered = vec![0_u32; count];
    covered[head as usize] = REACHED;
    for id in (0..=head as usize).rev() {
        if covered[id] == 0 {
            continue;
        }
        let (active, checkpoint, parents) = rows[id];
        let resolved = covered[id] | active | checkpoint;
        for &parent in parents {
            let parent = parent as usize;
            missing |= rows[parent].0 & !resolved;
            covered[parent] |= resolved;
        }
    }
    Some(missing)
}

/// Classify every row relative to one admission or removal. Each row is
/// parent-first, with bit 6 marking a signed change (a revocation pin or
/// readmission). A change belongs to this epoch only if it follows the
/// selected origin. After a merge, one changed path suffices. Distinguish
/// the first change from later rows: the first pin cannot also answer it.
///
/// Input: count, origin ordinal, then rows in verified import order.
/// Output: 0 unrelated, 1 uninterrupted, 2 first change, 3 after a change.
pub fn membership_epoch(input: &[u32]) -> Option<Vec<u32>> {
    let (&count, tail) = input.split_first()?;
    let (&origin, mut tail) = tail.split_first()?;
    let count = count as usize;
    if !(1..=RESOLUTION_LIMIT).contains(&count)
        || origin as usize >= count
        || tail.len() < count
        || input.len() > RESOLUTION_WORDS
    {
        return None;
    }
    let mut phases = Vec::with_capacity(count);
    for id in 0..count {
        let (header, parents, next) = read_row(id, tail, true)?;
        if header & 32 != 0 {
            return None;
        }
        tail = next;
        let prior = parents
            .iter()
            .map(|&parent| phases[parent as usize])
            .max()
            .unwrap_or(0);
        phases.push(match prior {
            _ if id == origin as usize => 1,
            0 => 0,
            1 if header & 64 == 0 => 1,
            1 => 2,
            _ => 3,
        });
    }
    tail.is_empty().then_some(phases)
}

/// More branches may arrive while disconnected than can be signed in one
/// merge. Keep one word per record, propagating groups of up to 64 heads.
/// A revoked signature is common only if every group reaches it. Once a
/// signature fails this test, exclude it and all its descendants in a
/// single forward pass. The result uses zero-based newest-first ordinals.
pub fn effective_rows(input: &[u32]) -> Option<Vec<u32>> {
    let (&count, tail) = input.split_first()?;
    let (&heads, mut tail) = tail.split_first()?;
    let count = count as usize;
    if !(2..=RESOLUTION_LIMIT).contains(&count)
        || !(2..=count).contains(&(heads as usize))
        || tail.len() < count
        || input.len() > RESOLUTION_WORDS
    {
        return None;
    }
    let mut selected = Vec::with_capacity(heads as usize);
    let mut common = Vec::new();
    let mut parents = vec![&[][..]; count];
    for id in (0..count).rev() {
        let (header, previous, next) = read_row(id, tail, true)?;
        tail = next;
        parents[id] = previous;
        if header & 32 != 0 {
            selected.push(id as u32);
        }
        // Every valid record descends from the only root.
        if id != 0 && header & 64 != 0 {
            common.push(id);
        }
    }
    if !tail.is_empty() || selected.len() != heads as usize {
        return None;
    }
    if common.is_empty() {
        return Some(selected);
    }
    let mut excluded = vec![false; count];
    let mut reached = vec![0_u64; count];
    for batch in selected.chunks(64) {
        let Some(&first) = common.last() else { break };
        let last = batch[0] as usize;
        let all = u64::MAX >> (64 - batch.len());
        reached.fill(0);
        for (index, &id) in batch.iter().enumerate() {
            reached[id as usize] = 1 << index;
        }
        for id in (first..=last).rev() {
            let mask = reached[id];
            if mask == 0 {
                continue;
            }
            for &parent in parents[id] {
                reached[parent as usize] |= mask;
            }
        }
        common.retain(|&id| {
            excluded[id] = reached[id] != all;
            !excluded[id]
        });
    }
    for (id, previous) in parents.iter().enumerate() {
        if previous.iter().any(|&parent| excluded[parent as usize]) {
            excluded[id] = true;
        }
    }
    if selected.iter().any(|&id| !excluded[id as usize]) {
        selected.retain(|&id| !excluded[id as usize]);
    }
    Some(selected)
}

fn walk(input: &[u32], filter: bool) -> Option<u32> {
    let (&count, tail) = input.split_first()?;
    let (&heads, mut tail) = tail.split_first()?;
    let count = count as usize;
    if !(2..=RESOLUTION_LIMIT).contains(&count)
        || !(2..=16).contains(&heads)
        || count < heads as usize
        || tail.len() < count
        || input.len() > RESOLUTION_WORDS
    {
        return None;
    }
    let all = (1_u32 << heads) - 1;
    let dominated = 1_u32 << 16;
    let mut reached = vec![0_u32; count];
    let mut assigned = 0;
    let mut winner = 0;
    let mut ambiguous = false;
    let mut excluded = 0;
    for id in (0..count).rev() {
        let (header, parents, next) = read_row(id, tail, filter)?;
        tail = next;
        let mut mask = reached[id];
        if header & 32 != 0 {
            if assigned >= heads {
                return None;
            }
            mask |= 1 << assigned;
            assigned += 1;
        }
        if filter {
            if header & 64 != 0 && mask != all {
                excluded |= mask;
            }
        } else if mask == all {
            // Every older ancestor of this record is dominated. A second
            // undominated common ancestor makes the authority ambiguous.
            ambiguous |= winner != 0;
            winner = id as u32 + 1;
            mask |= dominated;
        }
        for &parent in parents {
            reached[parent as usize] |= mask;
        }
    }
    if !tail.is_empty() || assigned != heads {
        return None;
    }
    if filter {
        return Some(if excluded == all {
            all
        } else {
            all & !excluded
        });
    }
    Some(if ambiguous { 0 } else { winner })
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
    fn device_merge_separates_new_roles_from_old_or_conflicting_grants() {
        let owner = 4 | (4 << 10) | (4 << 13);
        let role = 1 | (1 << 10) | (3 << 13);
        let mut words = [2, owner, role, 1 | (1 << 10), 2 << 13];
        assert_eq!(merge_devices(&mut words), Some(3));
        assert_eq!(words, [2, 4, 3, 0, 2]);
        for conflict in [1 << 7, 1 << 8] {
            let mut rows = [2, owner, role | conflict];
            let before = rows;
            assert_eq!(merge_devices(&mut rows), Some(0));
            assert_eq!(rows, before);
        }
        let capable = owner | (1 << 9);
        assert_eq!(merge_devices(&mut [34, capable, role]), Some(0));
        let mut assigned = [34, capable, role | (2 << 3) | (1 << 8)];
        assert_eq!(merge_devices(&mut assigned), Some(2));
        assert_eq!(assigned, [34, 4, 2]);
        assert_eq!(merge_devices(&mut [34, capable | (5 << 3), role]), Some(0));
        assert_eq!(merge_devices(&mut [2, owner, role | (1 << 16)]), None);
        assert_eq!(merge_devices(&mut [2, owner, 4 << 13]), None);
        assert_eq!(merge_devices(&mut [2, owner, 0]), None);
        assert_eq!(merge_devices(&mut [2, owner, -1]), None);
    }

    #[test]
    fn device_merge_bounds_every_head_and_keeps_the_first_sixteen_survivors() {
        let mut words = [0; DEVICE_MERGE_WORDS];
        words[0] = 16;
        words[1] = 4;
        words[2..17].fill(1); // The ancestor's fifteen members all left.
        for i in 0..16 {
            let offset = 10 + 3 * i;
            words[1] |= 4 << offset;
            words[17 + 15 * i..32 + 15 * i].fill(1 << offset);
        }
        let mut invalid = words;
        invalid[2] |= 1 << 10;
        assert_eq!(merge_devices(&mut invalid), None);
        assert_eq!(merge_devices(&mut words), Some(16));
        assert_eq!(words[1], 4);
        assert_eq!(words[2..17], [0; 15]);
        assert_eq!(words[17..32], [1; 15]);
        assert!(words[32..].iter().all(|&role| role == 0));
    }

    #[test]
    fn account_merge_picks_role_and_pin_independently_and_preserves_deny() {
        // Confirming. The latest title edit carries the old member role.
        // A moderator promotion and a newer pin were on separate branches.
        let mut rows = [8 | 64, 16, 0x30003, 0, 17, 0x30003, 0, 32, 0x7000f, 0x40002];
        let expected = 3 | (1 << 5) | (5 << 8) | (1 << 24);
        assert_eq!(merge_account(&rows), Some(expected));
        rows[0] |= 32;
        assert_eq!(merge_account(&rows), Some(expected & 0xffffff));
        rows[0] = 64;
        assert_eq!(merge_account(&rows), Some(3 | (1 << 5) | (9 << 24)));
        rows[0] = 16 | 64;
        assert_eq!(merge_account(&rows), Some(0));
    }

    #[test]
    fn account_merge_refuses_ambiguous_evidence_or_malformed_ordinals() {
        for conflict in [4, 8, 12] {
            assert_eq!(merge_account(&[4, 18, 1, 0, 16 | conflict, 1, 0]), Some(0));
        }
        assert_eq!(merge_account(&[17 << 6, 16, 1, 0]), Some(0));
        for bad in [
            [5, 16, 1, 0],
            [24, 16, 1, 0],
            [-1, 16, 1, 0],
            [0, 0, 1, 0],
            [0, (1 << 34) + 16, 1, 0],
            [0, 16, 5, 0],
            [0, 16, 0x20001, 0],
            [0, 16, 1, 1],
            [64, 16, 1, 2],
            [0, 16, 1, 0x20000],
            [0, 16, -1, 0],
            [0, 16, 1, -1],
        ] {
            assert_eq!(merge_account(&bad), None);
        }
        assert_eq!(merge_account(&[]), None);
        assert_eq!(merge_account(&[0, 16, 1, 0, 16]), None);
        let mut full = vec![16 | 4];
        for _ in 0..16 {
            full.extend([1 << 34 | 2, 0xffff_ffff, 0]);
        }
        assert_eq!(merge_account(&full), Some(1 | 64 | (0xffff_ffff << 8)));
        full.extend([16, 1, 0]);
        assert_eq!(merge_account(&full), None);
    }

    #[test]
    fn group_receipts_select_a_single_progress_state_and_only_live_gateways() {
        for states in 0u8..=127 {
            let result = account_delivery(states).unwrap();
            let best = [32, 64, 1, 2, 4, 8, 16]
                .iter()
                .fold(0, |found, bit| if states & bit != 0 { *bit } else { found });
            assert_eq!(result.best, best);
            assert_eq!(result.gateways & !states, 0);
            assert_eq!(result.gateways & 96, 0);
            if states & 24 != 0 {
                assert_eq!(result.gateways, states & 24);
            } else {
                assert_eq!(result.gateways, states & 7);
            }
        }
        assert_eq!(account_delivery(128), None);
    }

    #[test]
    fn a_listed_device_cannot_override_a_revocation_or_substitute_an_identity() {
        let evidence = DeviceEvidence {
            listed: 0b111111,
            revoked: 1,
            excluded: 2,
            approved: 7,
            known: 0b011111,
            matches: 0b010111,
        };
        assert_eq!(
            evidence.classify(false, false),
            Some(DeviceAdmission {
                current: 0b010100,
                retained: 8,
                pending: 0,
            })
        );
        assert_eq!(
            evidence.classify(true, false),
            Some(DeviceAdmission {
                current: 4,
                retained: 0,
                pending: 0b111000,
            })
        );
        assert_eq!(
            evidence.classify(true, true),
            Some(DeviceAdmission::default())
        );
        assert_eq!(
            DeviceEvidence {
                matches: 32,
                ..evidence
            }
            .classify(false, false),
            None
        );
        assert_eq!(
            DeviceEvidence {
                revoked: 64,
                ..evidence
            }
            .classify(true, false),
            None
        );
    }

    #[test]
    fn mutation_order_preserves_deletes_and_separate_actor_emoji_pairs() {
        const DEVICE: u32 = 0xdc;
        const SIBLING: u32 = 0xa4;
        let rows = [
            DEVICE | 1,
            SIBLING | 2,
            0x83,
            0x183,
            SIBLING | 1,
            0x83,
            0x85,
            0x9d,
            0xcd,
            0xd5,
            0xd9,
            0x7d,
            0x103,
        ];
        assert_eq!(mutation_winners(&rows), Some(0b11_1010));
        assert_eq!(mutation_winners(&[DEVICE | 1]), Some(1));
        assert_eq!(mutation_winners(&[0x83; 32]), Some(1 << 31));
        assert_eq!(mutation_winners(&[]), None);
        assert_eq!(mutation_winners(&[0x83; 33]), None);
        assert_eq!(mutation_winners(&[0x183]), None);
        assert_eq!(mutation_winners(&[0x83, 0x1dd]), None);
        assert_eq!(mutation_winners(&[0x80]), None);
    }

    #[test]
    fn history_notices_respect_admission_and_gaps() {
        assert_eq!(notice_requires_pull(&[5, 8, 8, 1, 3, 1]), Some(false));
        assert_eq!(notice_requires_pull(&[5, 8, 4]), Some(true));
        assert_eq!(notice_requires_pull(&[5, 8, 10]), Some(true));
        assert_eq!(notice_requires_pull(&[0, 0, 1]), Some(true));
        assert_eq!(
            notice_requires_pull(&[1, 1, 1].repeat(NOTICE_LIMIT)),
            Some(false)
        );
        assert_eq!(
            notice_requires_pull(&[1, 1, 1].repeat(NOTICE_LIMIT + 1)),
            None
        );
        for words in [
            vec![],
            vec![0, 0],
            vec![8, 7, 9],
            vec![0, 4, 4],
            vec![1, 2, 0],
            vec![0, 0, 1 << 53],
        ] {
            assert_eq!(notice_requires_pull(&words), None);
        }
    }

    #[test]
    fn inventory_progress_requires_a_whole_ordered_window() {
        let a = 1 << 53;
        let b = 2 << 53;
        assert_eq!(inventory_requests(&[0, 0, 0]), Some(0));
        assert_eq!(inventory_requests(&[a + 9, b, 0]), Some(0));
        assert_eq!(
            inventory_requests(&[a + 2, b + 6, 2, a + 9, b + 1, b + 6]),
            Some(5)
        );
        assert_eq!(
            inventory_requests(&[a + 2, 0, 4, a + 9, b + 1, b + 6]),
            Some(3)
        );
        for broken in [
            vec![0, 0],
            vec![0, 0, 1],
            vec![a, a, 0],
            vec![b, a, 0],
            vec![0, a, 0, a + 3],
            vec![0, 0, 0, b + 1, a + 3],
            vec![0, 0, 0, a + 1, a + 1],
            vec![a + 4, 0, 0, a + 3],
            vec![0, 0, 0, b],
            vec![0, 0, 0, 1],
            vec![0, 0, 0, 4 << 53],
            vec![0, 0, 2, a + 2],
        ] {
            assert_eq!(inventory_requests(&broken), None);
        }
        let mut full = vec![0, 0, 0];
        full.extend((1..=32).map(|i| a + i));
        assert_eq!(inventory_requests(&full), Some(u32::MAX));
        full[2] = u32::MAX as u64;
        assert_eq!(inventory_requests(&full), Some(0));
        full.push(a + 33);
        assert_eq!(inventory_requests(&full), None);
    }

    #[test]
    fn sibling_publication_respects_flight_and_admission() {
        use SiblingReplay::*;
        assert_eq!(sibling_replay(true, false, true, false), Dispatch);
        assert_eq!(sibling_replay(true, false, true, true), Wait);
        assert_eq!(sibling_replay(false, false, true, true), Park);
        assert_eq!(sibling_replay(true, true, true, true), Discard);
        assert_eq!(sibling_replay(false, false, false, false), Discard);
    }

    #[test]
    fn pending_retains_whole_suffixes_under_both_byte_limits() {
        let full = 64 * 1024;
        assert_eq!(
            pending_envelopes(&[1, full, full, 1, (1 << 17) | full]),
            Some(vec![2, 3, 4])
        );
        assert_eq!(pending_envelopes(&[full, full]), Some(vec![0, 1]));
        assert_eq!(pending_envelopes(&[1; 33]), Some((1..33).collect()));
        let mut rows = vec![1, full];
        rows.extend((1..=8).map(|id| (id << 17) | (full - 1)));
        assert_eq!(pending_envelopes(&rows), Some((2..10).collect()));
        assert_eq!(pending_envelopes(&[]), None);
        assert_eq!(pending_envelopes(&[0]), None);
        assert_eq!(pending_envelopes(&[full + 1]), None);
        assert_eq!(pending_envelopes(&[(1 << 17) | 1]), None);
        assert_eq!(pending_envelopes(&vec![1; PENDING_LIMIT + 1]), None);
    }

    #[test]
    fn checkpoint_repairs_follow_every_merged_path_and_only_that_head() {
        // Root devices A, B, C leave at row 1. Row 2 restores A.
        // Row 3 supplies B's cutoff. The merge removes A with a cutoff.
        let mut words = [
            5, 4, 7, 0, 0, 0, 0, 1, 0, 1, 0, 1, 1, 0, 2, 1, 1, 0, 1, 2, 2, 3,
        ];
        assert_eq!(missing_checkpoints(&words), Some(4));
        for (head, expected) in [(0, 0), (1, 7), (2, 6), (3, 5)] {
            words[1] = head;
            assert_eq!(missing_checkpoints(&words), Some(expected));
        }
        words[1] = 4;
        words[18] = 0; // A's second departure needs a new cutoff.
        assert_eq!(missing_checkpoints(&words), Some(5));
        assert_eq!(missing_checkpoints(&words[..21]), None);
        words[21] = 2;
        assert_eq!(missing_checkpoints(&words), None);
        for invalid in [
            &[1, 0, 1 << 31, 0, 0][..],
            &[1, 0, 0, 1 << 31, 0],
            &[1, 1, 0, 0, 0],
            &[1, 0, 0, 0, 32],
            &[1, 0, 0, 0, 0, 0],
        ] {
            assert_eq!(missing_checkpoints(invalid), None);
        }
    }

    #[test]
    fn epochs_ignore_concurrent_changes_but_remember_changed_merge_paths() {
        // 0 -> {1 origin, 2 changed}; 1 -> {3 changed, 4}; {2,4} -> 5;
        // {3,5} -> 6 -> 7. A concurrent change has no bearing on the grant.
        let words = [8, 1, 0, 65, 0, 65, 0, 65, 1, 1, 1, 2, 2, 4, 2, 3, 5, 65, 6];
        assert_eq!(membership_epoch(&words), Some(vec![0, 1, 0, 2, 1, 1, 3, 3]));
        assert_eq!(membership_epoch(&[1, 0, 64]), Some(vec![1]));
        for invalid in [
            &[0, 0][..],
            &[1, 1, 0],
            &[1, 0, 32],
            &[1, 0, 128],
            &[1, 0, 0, 0],
            &[2, 0, 0, 0],
            &[2, 0, 0, 1, 1],
            &[2, 0, 0, 2, 0, 0],
            &[2, 0, 0, 1],
        ] {
            assert_eq!(membership_epoch(invalid), None);
        }
    }

    #[test]
    fn revocation_selects_only_effective_branches() {
        let mut words = [5, 3, 33, 1, 33, 1, 33, 0, 1, 0, 0];
        assert_eq!(effective_heads(&words), Some(7));
        words[10] |= 64; // Shared root.
        assert_eq!(effective_heads(&words), Some(7));
        words[8] |= 64; // Shared by only the newest two branches.
        assert_eq!(effective_heads(&words), Some(4));
        words[6] |= 64; // No surviving head. Preserve the conflict.
        assert_eq!(effective_heads(&words), Some(7));
        assert_eq!(resolution(&words), None);
        words[8] |= 128;
        assert_eq!(effective_heads(&words), None);
    }

    #[test]
    fn resolution_rejects_multiple_incomparable_common_ancestors() {
        assert_eq!(resolution(&[4, 2, 33, 1, 33, 1, 1, 0, 0]), Some(2));
        // Two independent merges of the same competing branches.
        assert_eq!(
            resolution(&[5, 2, 34, 1, 2, 34, 1, 2, 1, 0, 1, 0, 0]),
            Some(0)
        );
        assert_eq!(resolution(&[3, 2, 33, 0, 33, 0, 0]), Some(1));
        for malformed in [
            &[][..],
            &[3, 1, 33, 0, 33, 0, 0],
            &[3, 2, 33, 2, 33, 0, 0],
            &[3, 2, 33, 0, 33, 0],
            &[3, 2, 34, 0, 0, 33, 0, 0],
            &[3, 2, 33, 0, 33, 0, 0, 0],
            &[3, 2, 33, 0, 1, 0, 0],
            &[3, 2, 33, 0, 32, 0],
            &[3, 2, 33, 0, 33, 0, 32],
        ] {
            assert_eq!(resolution(malformed), None);
        }
    }

    #[test]
    fn a_long_chain_with_sixteen_heads_needs_only_one_reach_mask_per_record() {
        let mut words = vec![RESOLUTION_LIMIT as u32, 16];
        let split = RESOLUTION_LIMIT as u32 - 17;
        for _ in 0..16 {
            words.extend([33, split]);
        }
        for id in (1..=split).rev() {
            words.extend([1, id - 1]);
        }
        words.push(0);
        assert_eq!(resolution(&words), Some(split + 1));
    }

    #[test]
    fn wide_revocation_requires_all_batches_to_reach_the_signature() {
        // The last head alone omits node 2. Everyone reaches node 1.
        let mut input = vec![132, 129];
        for _ in 0..128 {
            input.extend([33, 2]);
        }
        input.extend([33, 1, 65, 1, 65, 0, 0]);
        assert_eq!(effective_rows(&input), Some(vec![3]));
        input[258] = 97;
        assert_eq!(effective_rows(&input).unwrap().len(), 129);
        input[259] = 3;
        assert_eq!(effective_rows(&input), None);
        assert_eq!(effective_rows(&[3, 2, 34, 1, 1, 33, 0, 0]), None);
        assert_eq!(effective_rows(&[3, 2, 33, 0, 1, 0, 0]), None);
    }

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
