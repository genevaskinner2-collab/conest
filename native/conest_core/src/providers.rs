//! Bounds for one authenticated provider offer. The transport owner still
//! checks the live account, recipient, policy and the exact operation lease.
//! Nothing here can establish delivery or authority to delete an object.

const MAX_SEALED_BYTES: u64 = 4 * 1024 * 1024;
const MAX_IN_FLIGHT: u64 = 8;
const MAX_ATTEMPT_MS: u64 = 60_000;

/// Single and packed XMPP references share the deployed direct file
/// layout. Bound the total object, including one tag per position, by
/// both the receiving service and the local working set.
pub fn xmpp_bytes(
    size: u64,
    block: u64,
    count: u64,
    advertised: u64,
    occupied: u64,
    remaining_ms: u64,
) -> Option<u64> {
    if occupied >= 16 || !(1..=15 * 60 * 1000).contains(&remaining_ms) {
        return None;
    }
    let tail = count.checked_sub(1)?;
    crate::transfer::retained_piece_bytes(size, block, count, tail)?;
    let sealed = size.checked_add(count.checked_mul(16)?)?;
    (sealed <= advertised.min(MAX_SEALED_BYTES)).then_some(sealed)
}

#[test]
fn xmpp_slot_covers_every_position_within_the_original_notice() {
    const BLOCK: u64 = 131_072;
    for count in 1..=32 {
        let size = (count - 1) * BLOCK + 1;
        let sealed = size + 16 * count;
        assert_eq!(
            xmpp_bytes(size, BLOCK, count, sealed, 15, 900_000),
            Some(sealed)
        );
        assert_eq!(xmpp_bytes(size, BLOCK, count, sealed - 1, 0, 1), None);
        assert_eq!(xmpp_bytes(size, BLOCK, count + 1, u64::MAX, 0, 1), None);
    }
    let full = MAX_SEALED_BYTES - 32 * 16;
    assert_eq!(
        xmpp_bytes(full, BLOCK, 32, u64::MAX, 0, 1),
        Some(MAX_SEALED_BYTES)
    );
    assert_eq!(xmpp_bytes(full + 1, BLOCK, 32, u64::MAX, 0, 1), None);
    for (occupied, left) in [(16, 1), (0, 0), (0, 900_001), (u64::MAX, u64::MAX)] {
        assert_eq!(xmpp_bytes(1, BLOCK, 1, 17, occupied, left), None);
    }
    for (size, block, count) in [
        (0, BLOCK, 1),
        (1, 0, 1),
        (1, BLOCK, 0),
        (1, BLOCK, u64::MAX),
    ] {
        assert_eq!(xmpp_bytes(size, block, count, u64::MAX, 0, 1), None);
    }
}

/// One verified provider object. Only Pending, Cancelled and Received are
/// durable. A live read owns the slot before the host calls user policy.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum ReadPhase {
    Pending,
    Reading,
    Cancelled,
    Received,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReadEvent {
    Claim,
    Release,
    Cancel,
    Check,
    Commit,
    Receipt,
}

impl ReadPhase {
    /// The host supplies the exact current account, recipient, membership,
    /// grant and digest checks. A successful check alone cannot commit or
    /// revive anything. Reads end at the earlier of plan() and offer expiry.
    /// After commit the local receipt remains subject to offer expiry.
    pub fn advance(
        self,
        event: ReadEvent,
        observed_ms: u64,
        now_ms: u64,
        deadline_ms: u64,
    ) -> Option<Self> {
        use ReadEvent::*;
        use ReadPhase::*;
        let current = observed_ms <= now_ms && now_ms < deadline_ms;
        match (self, event) {
            (Pending, Claim) => Some(Reading),
            (Reading, Release) => Some(Pending),
            (Pending | Reading, Cancel) => Some(Cancelled),
            (Reading, Check) if current => Some(Reading),
            (Reading, Commit) if current => Some(Received),
            (Received, Receipt) if current => Some(Received),
            _ => None,
        }
    }
}

#[test]
fn read_slot_is_exclusive_and_cancellation_survives_late_work() {
    use ReadEvent::*;
    use ReadPhase::*;
    let active = Pending.advance(Claim, 0, 0, 0).unwrap();
    assert_eq!(active.advance(Claim, 0, 0, 0), None);
    assert_eq!(active.advance(Receipt, 5, 6, 8), None);
    assert_eq!(active.advance(Release, 0, 0, 0), Some(Pending));
    for phase in [Pending, active] {
        let denied = phase.advance(Cancel, 0, 0, 0).unwrap();
        assert_eq!(denied, Cancelled);
        for event in [Claim, Check, Release, Commit, Receipt, Cancel] {
            assert_eq!(denied.advance(event, 1, 2, 3), None);
        }
    }
}

#[test]
fn recheck_time_before_each_read_and_each_receipt() {
    use ReadEvent::*;
    use ReadPhase::*;
    let bound = plan(3, 100_000, 1).unwrap().timeout_ms as u64;
    assert_eq!(Reading.advance(Check, 0, 0, bound), Some(Reading));
    let done = Reading.advance(Commit, 2, bound - 1, bound).unwrap();
    assert_eq!(
        done.advance(Receipt, bound, bound + 1, 100_000),
        Some(Received)
    );
    for event in [Claim, Check, Release, Commit, Cancel] {
        assert_eq!(done.advance(event, 1, 2, 3), None);
    }
    for (phase, event) in [(Reading, Check), (Reading, Commit), (done, Receipt)] {
        for (observed, now) in [(5, 4), (0, bound), (0, u64::MAX)] {
            assert_eq!(phase.advance(event, observed, now, bound), None);
        }
    }
}

/// One optional copy of an already authenticated direct file. The host
/// owns the account, pairing, address and the durable Claim. This decision
/// can admit a review, never a mailbox action on its own.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum MailAction {
    Wait,
    Request,
    Send,
    Download,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MailCopy {
    pub receiver: bool,
    pub requested: bool,
    pub announced: bool,
    pub active: bool,
    pub attempted: bool,
}

impl MailCopy {
    /// Only a new recipient request starts the clock. Waiting, submitting
    /// and reading must all fit inside the original request's lifetime.
    /// A charged attempt can still finish, but cannot invite another send.
    pub fn review(
        self,
        plain_bytes: u64,
        other_requests: u64,
        elapsed_ms: u64,
        deadline_left_ms: Option<u64>,
    ) -> Option<(MailAction, u32)> {
        const LIFETIME_MS: u64 = 15 * 60 * 1000;
        if !(1..=131_072).contains(&plain_bytes) || other_requests >= 16 {
            return None;
        }
        let left = match deadline_left_ms {
            Some(left) if left > 0 && elapsed_ms.saturating_add(left) <= LIFETIME_MS => left,
            None if !self.requested && elapsed_ms == 0 => LIFETIME_MS,
            _ => return None,
        };
        use MailAction::*;
        let action = match (
            self.receiver,
            self.requested,
            self.announced,
            self.active,
            self.attempted,
        ) {
            (true, false, false, false, false) => Request,
            (true, true, false, false, false) => Wait,
            (true, true, true, false, false) => Download,
            (true, true, true, true, false) => Wait,
            (false, true, false, false, false) => Send,
            (false, true, false, _, _) => Wait,
            _ => return None,
        };
        Some((action, left as u32))
    }
}

#[test]
fn mail_review_never_renews_a_request_or_reopens_a_handoff() {
    use MailAction::*;
    let mut copy = MailCopy {
        receiver: true,
        requested: false,
        announced: false,
        active: false,
        attempted: false,
    };
    assert_eq!(copy.review(131_072, 15, 0, None), Some((Request, 900_000)));
    assert_eq!(copy.review(1, 16, 0, None), None);
    for size in [0, 131_073, u64::MAX] {
        assert_eq!(copy.review(size, 0, 0, None), None);
    }
    copy.requested = true;
    assert_eq!(copy.review(1, 0, 0, None), None);
    assert_eq!(copy.review(1, 0, 899_999, Some(1)), Some((Wait, 1)));
    for (elapsed, left) in [(0, 0), (0, 900_001), (1, 900_000), (u64::MAX, 1)] {
        assert_eq!(copy.review(1, 0, elapsed, Some(left)), None);
    }
    copy.announced = true;
    assert_eq!(copy.review(1, 0, 10, Some(5)), Some((Download, 5)));
    copy.active = true;
    assert_eq!(copy.review(1, 0, 10, Some(5)), Some((Wait, 5)));
    copy.active = false;
    copy.receiver = false;
    assert_eq!(copy.review(1, 0, 10, Some(5)), None);
    copy.announced = false;
    assert_eq!(copy.review(1, 0, 10, Some(5)), Some((Send, 5)));
    for (active, attempted) in [(true, false), (true, true), (false, true)] {
        copy.active = active;
        copy.attempted = attempted;
        assert_eq!(copy.review(1, 0, 10, Some(5)), Some((Wait, 5)));
    }
}

/// Renewal of a read window, separate from the health of its live leases.
/// A server-wide pause prevents new reads through every alias. The timer
/// is useful only if the grant can still be valid when the pause ends.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
pub enum ReadWindow {
    Withdraw,
    Ready,
    Wait,
    Drain,
    DrainAndWait,
}

pub fn read_window(
    authorized: bool,
    pending: bool,
    remaining_ms: Option<i64>,
    pause_us: u64,
) -> ReadWindow {
    use ReadWindow::*;
    if !authorized || remaining_ms.is_some_and(|remaining| remaining <= 0) {
        return Withdraw;
    }
    if pause_us == 0 {
        return Ready;
    }
    // BlockWakeups rounds the deadline up to whole milliseconds.
    let recheck = remaining_ms.is_none_or(|ms| pause_us.div_ceil(1000) < ms as u64);
    match (pending, recheck) {
        (false, false) => Withdraw,
        (false, true) => Wait,
        (true, false) => Drain,
        (true, true) => DrainAndWait,
    }
}

#[test]
fn a_pause_drains_only_current_reads_and_never_renews_a_dead_grant() {
    use ReadWindow::*;
    for pending in [false, true] {
        for remaining in [None, Some(-1), Some(0), Some(100)] {
            assert_eq!(read_window(false, pending, remaining, 1), Withdraw);
            assert_eq!(read_window(false, pending, remaining, 0), Withdraw);
        }
        assert_eq!(read_window(true, pending, Some(-1), 0), Withdraw);
        assert_eq!(read_window(true, pending, Some(0), 1), Withdraw);
        assert_eq!(read_window(true, pending, None, 0), Ready);
        assert_eq!(read_window(true, pending, Some(1), 0), Ready);
        let retry = if pending { DrainAndWait } else { Wait };
        let no_retry = if pending { Drain } else { Withdraw };
        assert_eq!(read_window(true, pending, None, 1), retry);
        assert_eq!(read_window(true, pending, Some(2), 1000), retry);
        assert_eq!(read_window(true, pending, Some(2), 1001), no_retry);
        assert_eq!(read_window(true, pending, Some(2), 2000), no_retry);
        assert_eq!(read_window(true, pending, Some(2), u64::MAX), no_retry);
        assert_eq!(read_window(true, pending, Some(i64::MAX), u64::MAX), retry);
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
pub enum Registration {
    Skip,
    Start,
    Join,
    Busy,
}

/// A renewal is possible only for an existing, dated registration.
/// The UI may join identical credential-free work but can never infer
/// acceptance of a different invite, password, route or account.
pub fn registration(
    remaining_us: Option<i64>,
    last_attempt_us: Option<i64>,
    pending: bool,
    same_request: bool,
) -> Registration {
    const HOUR_US: i64 = 3_600_000_000;
    if let Some(remaining) = remaining_us
        && (pending || remaining > 72 * HOUR_US || last_attempt_us.is_some_and(|age| age < HOUR_US))
    {
        return Registration::Skip;
    }
    if !pending {
        Registration::Start
    } else if same_request {
        Registration::Join
    } else {
        Registration::Busy
    }
}

#[test]
fn registration_never_repeats_a_pending_or_early_renewal() {
    use Registration::*;
    const HOUR: i64 = 3_600_000_000;
    assert_eq!(registration(None, None, false, false), Start);
    assert_eq!(registration(None, None, true, true), Join);
    assert_eq!(registration(None, None, true, false), Busy);
    assert_eq!(registration(Some(HOUR * 72 + 1), None, false, false), Skip);
    assert_eq!(registration(Some(HOUR * 72), None, false, false), Start);
    assert_eq!(registration(Some(0), Some(HOUR - 1), false, false), Skip);
    assert_eq!(registration(Some(-1), Some(HOUR), false, false), Start);
    assert_eq!(registration(Some(-1), Some(-1), false, false), Skip);
    assert_eq!(registration(Some(-1), None, true, true), Skip);
}

/// Choose at most two locally authorized destinations. Put a mutually
/// known destination first, preserving configured order for the others.
/// A fresh attempt rotates the primary and keeps the original as fallback.
/// All addresses and identity pins stay with the transfer owner.
pub fn relay_pair(count: u32, shared: Option<u32>, failures: u64) -> Option<(u32, Option<u32>)> {
    let preferred = shared.unwrap_or(0);
    if preferred >= count {
        return None;
    }
    if count == 1 {
        return Some((0, None));
    }
    let rank = (failures % u64::from(count)) as u32;
    let other = |n: u32| if n <= preferred { n - 1 } else { n };
    Some(if rank == 0 {
        (preferred, Some(other(1)))
    } else {
        (other(rank), Some(preferred))
    })
}

/// Prefer *all* mutually known servers or addresses before an address
/// known only to us. Within either group retain the user's ordering. The
/// bit mask is limited to positive signed words for the native interface.
pub fn shared_pair(count: u32, shared: u64, failures: u64) -> Option<(u32, Option<u32>)> {
    if !(1..=63).contains(&count) || shared >> count != 0 {
        return None;
    }
    if shared.count_ones() <= 1 {
        return relay_pair(
            count,
            (shared != 0).then_some(shared.trailing_zeros()),
            failures,
        );
    }
    let mut ranked = (0..count)
        .filter(|&i| shared & (1 << i) != 0)
        .chain((0..count).filter(|&i| shared & (1 << i) == 0));
    let first = ranked.next()?;
    let rotation = (failures % u64::from(count)) as usize;
    let other = ranked.nth(rotation.saturating_sub(1))?;
    Some(if rotation == 0 {
        (first, Some(other))
    } else {
        (other, Some(first))
    })
}

/// A usable alias on one original server gets one whole-file retry
/// before rotating. Otherwise avoid repeating two failed addresses.
/// Keep one mutual server in each pair whenever possible.
pub fn relay_destinations(
    count: u32,
    shared: u64,
    aliases: u64,
    failures: u64,
) -> Option<(u32, Option<u32>)> {
    let initial = shared_pair(count, shared, 0)?;
    if aliases >> count != 0 {
        return None;
    }
    if count <= 2 || failures == 0 {
        return Some(initial);
    }
    let original = (1_u64 << initial.0) | (1_u64 << initial.1?);
    let round = failures - u64::from(aliases & original != 0);
    if round == 0 {
        return Some(initial);
    }
    let n = u64::from(count);
    let known = u64::from(shared.count_ones());
    if known == 0 || known == n {
        // All have equal priority. Try two new servers.
        let at = (round % n) * 2 % n;
        return Some((at as u32, Some(((at + 1) % n) as u32)));
    }
    let candidate = 1 + round % (n - 1);
    let retained = (round - 1) % known;
    let ranked = |rank: u64| {
        (0..count)
            .filter(|&i| shared & (1 << i) != 0)
            .chain((0..count).filter(|&i| shared & (1 << i) == 0))
            .nth(rank as usize)
    };
    Some((
        ranked(candidate)?,
        Some(ranked(if retained == candidate { 0 } else { retained })?),
    ))
}

/// Prefer a saved, still verifiable route within its existing priority
/// class. A saved local-only route cannot displace a shared server. The
/// server/address distinction and retry rotation are unchanged.
pub fn resume_pair(
    count: u32,
    shared: u64,
    reusable: u64,
    aliases: Option<u64>,
    failures: u64,
) -> Option<(u32, Option<u32>)> {
    if !(1..=63).contains(&count) || (shared | reusable | aliases.unwrap_or(0)) >> count != 0 {
        return None;
    }
    let mut order = [0_u32; 63];
    let mut rank = 0;
    let mut ranked_aliases = 0;
    let all = (1_u64 << count) - 1;
    for class in [shared, all ^ shared] {
        for mut group in [class & reusable, class & !reusable] {
            while group != 0 {
                let i = group.trailing_zeros();
                order[rank] = i;
                if aliases.unwrap_or(0) & (1 << i) != 0 {
                    ranked_aliases |= 1 << rank;
                }
                rank += 1;
                group &= group - 1;
            }
        }
    }
    let ranked_shared = (1_u64 << shared.count_ones()) - 1;
    let (first, second) = if aliases.is_some() {
        relay_destinations(count, ranked_shared, ranked_aliases, failures)?
    } else {
        shared_pair(count, ranked_shared, failures)?
    };
    Some((order[first as usize], second.map(|i| order[i as usize])))
}

#[cfg(test)]
mod pair_tests {
    use super::{relay_destinations, relay_pair, resume_pair, shared_pair};

    #[test]
    fn saved_destinations_only_break_ties_and_retain_their_aliases() {
        assert_eq!(resume_pair(5, 0, 8, Some(0), 0), Some((3, Some(0))));
        assert_eq!(resume_pair(5, 6, 8, Some(0), 0), Some((1, Some(2))));
        assert_eq!(resume_pair(5, 6, 12, None, 0), Some((2, Some(1))));
        assert_eq!(resume_pair(5, 0, 8, Some(8), 1), Some((3, Some(0))));
        assert_eq!(resume_pair(5, 0, 8, Some(2), 1), Some((1, Some(2))));
        assert_eq!(resume_pair(63, 0, 1 << 62, None, 0), Some((62, Some(0))));
        for n in 1..=6 {
            for shared in 0..1_u64 << n {
                for turn in 0..=u64::from(n) {
                    assert_eq!(
                        resume_pair(n, shared, 0, None, turn),
                        shared_pair(n, shared, turn)
                    );
                    assert_eq!(
                        resume_pair(n, shared, 0, Some(1), turn),
                        relay_destinations(n, shared, 1, turn)
                    );
                }
            }
        }
    }

    #[test]
    fn failed_servers_rotate_but_an_available_alias_has_one_retry() {
        let pick = relay_destinations;
        assert_eq!(pick(5, 0, 0, 1), Some((2, Some(3))));
        assert_eq!(pick(5, 31, 0, 2), Some((4, Some(0))));
        assert_eq!(pick(5, 0, 2, 1), Some((0, Some(1))));
        assert_eq!(pick(5, 0, 2, 2), Some((2, Some(3))));
        assert_eq!(pick(5, 0, 4, 1), Some((2, Some(3))));
        for n in 1..=8 {
            for shared in 0..1_u64 << n {
                for aliases in [0, 1, (1 << n) - 1] {
                    let mut reached = 0;
                    for turn in (0..=u64::from(n)).chain([u64::MAX]) {
                        let (a, b) = pick(n, shared, aliases, turn).unwrap();
                        assert_ne!(Some(a), b);
                        assert_eq!(b.is_some(), n > 1);
                        let chosen = (1 << a) | b.map_or(0, |i| 1 << i);
                        assert!(shared == 0 || chosen & shared != 0);
                        if turn != u64::MAX {
                            reached |= chosen;
                        }
                    }
                    assert_eq!(reached, (1 << n) - 1);
                }
            }
        }
    }

    #[test]
    fn shared_routes_are_tried_before_unshared_routes() {
        for count in 1..=10 {
            for shared in 0..1_u64 << count {
                let mut order: Vec<_> = (0..count).collect();
                order.sort_by_key(|&i| shared & (1 << i) == 0);
                for retry in 0..=count {
                    let mut expected = order.clone();
                    let at = (retry % count) as usize;
                    let first = expected.remove(at);
                    assert_eq!(
                        shared_pair(count, shared, u64::from(retry)),
                        Some((first, expected.first().copied()))
                    );
                }
            }
        }
        assert_eq!(shared_pair(0, 0, 0), None);
        assert_eq!(shared_pair(3, 8, 0), None);
        assert_eq!(shared_pair(64, 0, 0), None);
        assert_eq!(shared_pair(63, 1 << 62 | 2, 0), Some((1, Some(62))));
    }

    #[test]
    fn no_address_is_invented_and_all_aliases_can_be_tried() {
        assert_eq!(relay_pair(0, None, 1), None);
        assert_eq!(relay_pair(3, Some(3), 0), None);
        assert_eq!(relay_pair(1, None, u64::MAX), Some((0, None)));
        for count in 2..12 {
            for shared in 0..count {
                let mut seen = 0;
                for retry in 0..count {
                    let (first, Some(second)) =
                        relay_pair(count, Some(shared), u64::from(retry)).unwrap()
                    else {
                        panic!("missing alternative");
                    };
                    assert!(first < count && second < count && first != second);
                    assert_eq!(if retry == 0 { first } else { second }, shared);
                    seen |= 1u32 << first;
                }
                assert_eq!(seen, (1 << count) - 1);
            }
        }
    }
}

/// Plan a compact upload checkpoint and the ciphertext needed for the
/// next availability query. Checkpoints never include the final block.
/// At most fifteen intermediate writes, spaced by at least 8 MiB.
pub fn relay_prefix(
    bytes: u64,
    block: u32,
    count: u32,
    index: u32,
    saved: u32,
) -> Option<(u32, u32)> {
    if block == 0
        || u64::from(block) + 16 > MAX_SEALED_BYTES
        || count > 16_384
        || bytes.div_ceil(u64::from(block)) != u64::from(count)
        || index >= count
        || saved >= count
    {
        return None;
    }
    let stride = (8_u32 * 1024 * 1024)
        .div_ceil(block)
        .max(count.div_ceil(16));
    if !saved.is_multiple_of(stride) {
        return None;
    }
    let boundary = (index.max(saved) / stride + 1) * stride;
    // Keep at most eight ordinary 128 KiB blocks and their authentication
    // tags. Never prefetch beyond the last locally accepted position.
    let batch = saved
        .saturating_sub(index)
        .min(MAX_IN_FLIGHT as u32)
        .min((1024 * 1024 + 8 * 16) / (block + 16));
    Some((if boundary < count { boundary } else { 0 }, batch))
}

#[test]
fn interrupted_uploads_bound_writes_and_preparation() {
    const BLOCK: u32 = 128 * 1024;
    for count in [1, 63, 64, 65, 800, 1024, 1025, 16_384] {
        let bytes = u64::from(count * BLOCK - 11);
        let mut saved = 0;
        let mut writes = 0;
        loop {
            let (next, batch) = relay_prefix(bytes, BLOCK, count, saved, saved).unwrap();
            assert_eq!(batch, 0);
            if next == 0 {
                break;
            }
            assert!(next >= saved + 64 && next < count);
            assert_eq!(relay_prefix(bytes, BLOCK, count, saved, next).unwrap().1, 8);
            assert_eq!(
                relay_prefix(bytes, BLOCK, count, next - 1, next).unwrap().1,
                1
            );
            saved = next;
            writes += 1;
        }
        assert!(writes < 16);
        assert_eq!(writes == 0, count <= 64);
    }
    let bytes = 65 * u64::from(BLOCK);
    assert_eq!(relay_prefix(bytes, BLOCK, 65, 0, 0), Some((64, 0)));
    assert_eq!(relay_prefix(bytes, BLOCK, 65, 0, 64), Some((0, 8)));
    assert_eq!(relay_prefix(bytes, BLOCK, 65, 0, 63), None);
    assert_eq!(relay_prefix(bytes, BLOCK, 65, 65, 0), None);
    assert_eq!(relay_prefix(bytes, BLOCK, 65, 0, 65), None);
    assert_eq!(relay_prefix(bytes, 0, 65, 0, 0), None);
    assert_eq!(relay_prefix(bytes, BLOCK, 64, 0, 0), None);
}

/// A saved announcement alone never authorizes reuse. Under the original
/// pin and read secret the relay must confirm each exact sealed object.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RelayResume {
    Abort,
    Put,
    Query { start: u32, end: u32 },
    Reuse,
}

pub fn relay_resume(
    count: u32,
    index: u32,
    remaining_ms: i64,
    authorized: bool,
    same_object: bool,
    checked: bool,
    held: bool,
) -> RelayResume {
    if !authorized || count > 16_384 || index >= count || (held && !checked) {
        return RelayResume::Abort;
    }
    if !same_object || remaining_ms <= 0 {
        return RelayResume::Put;
    }
    if checked {
        return if held {
            RelayResume::Reuse
        } else {
            RelayResume::Put
        };
    }
    let start = index / 64 * 64;
    RelayResume::Query {
        start,
        end: count.min(start + 64),
    }
}

#[cfg(test)]
mod resume_tests {
    use super::{RelayResume::*, relay_resume as next};

    #[test]
    fn fresh_confirmation_is_scoped_to_the_same_live_object() {
        assert_eq!(next(1, 0, 1, true, true, true, true), Reuse);
        assert_eq!(next(1, 0, 1, true, true, true, false), Put);
        assert_eq!(next(1, 0, 1, true, false, true, true), Put);
        assert_eq!(next(1, 0, 0, true, true, true, true), Put);
        assert_eq!(next(1, 0, 1, false, true, true, true), Abort);
        assert_eq!(next(1, 0, 1, true, true, false, true), Abort);
        for (total, at) in [(0, 0), (1, 1), (16_385, 0)] {
            assert_eq!(next(total, at, 1, true, true, false, false), Abort);
        }
    }

    #[test]
    fn every_restart_window_contains_the_piece_and_fits_the_relay() {
        for total in [1, 63, 64, 65, 16_384] {
            for index in 0..total {
                let Query { start, end } = next(total, index, 1, true, true, false, false) else {
                    panic!("expected query");
                };
                assert!(start <= index && index < end && end <= total);
                assert!(end - start <= 64 && start % 64 == 0);
            }
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RelayDispatch {
    Stop,
    WaitForChange,
    Initial,
    Stalled,
    Wait(u64),
}

/// The relay's v1 scope is a bit set. Messages-only registrations must
/// never occupy a file destination. The relay still verifies the actual
/// token and its current server-side quota on every mutation.
pub fn mutation_window_us(
    scope: u8,
    expiry_us: u64,
    now_us: u64,
    requested_us: u64,
) -> Option<u64> {
    const BLOBS: u8 = 2;
    if scope & BLOBS == 0 || expiry_us > 8_640_000_000_000_000_000 || requested_us == 0 {
        return None;
    }
    let remaining = expiry_us.checked_sub(now_us)?;
    (remaining > 0).then_some(requested_us.min(remaining))
}

#[test]
fn file_commands_require_explicit_scope_and_cannot_outlive_a_grant() {
    for scope in 0..=u8::MAX {
        let allowed = scope & 2 != 0;
        assert_eq!(
            mutation_window_us(scope, 20000, 19000, 5000),
            allowed.then_some(1000)
        );
        assert_eq!(
            mutation_window_us(scope, 20000, 19000, 100),
            allowed.then_some(100)
        );
        assert_eq!(mutation_window_us(scope, 20, 20, 100), None);
        assert_eq!(mutation_window_us(scope, 20, 30, 100), None);
        assert_eq!(mutation_window_us(scope, u64::MAX, 1, 100), None);
    }
}

/// Decide when to leave a relay copy after the initial grace period.
/// A tail block may arrive first, so use the number of distinct blocks
/// served, never the largest index. This cannot establish delivery.
pub fn relay_dispatch(
    total: u64,
    served: u64,
    blocked: bool,
    idle_ms: u64,
    stall_ms: u64,
) -> RelayDispatch {
    if total > 16_384 || served >= total {
        RelayDispatch::Stop
    } else if blocked {
        RelayDispatch::WaitForChange
    } else if served == 0 {
        RelayDispatch::Initial
    } else if idle_ms >= stall_ms {
        RelayDispatch::Stalled
    } else {
        RelayDispatch::Wait(stall_ms - idle_ms)
    }
}

/// A mailbox refusal applies to every file endpoint of the same relay.
/// A different available destination contributes a zero delay. Preserve
/// the original stop and event-only decisions even during a refusal.
pub fn relay_dispatch_after(
    total: u64,
    served: u64,
    blocked: bool,
    idle_ms: u64,
    stall_ms: u64,
    available_ms: u64,
) -> RelayDispatch {
    use RelayDispatch::*;
    match relay_dispatch(total, served, blocked, idle_ms, stall_ms) {
        Initial | Stalled if available_ms > 0 => Wait(available_ms),
        Wait(delay) => Wait(delay.max(available_ms)),
        decision => decision,
    }
}

#[cfg(test)]
mod dispatch_tests {
    use super::{RelayDispatch::*, relay_dispatch as dispatch};

    #[test]
    fn finished_invalid_and_paused_transfers_do_not_arm_timers() {
        for (total, served) in [(0, 0), (1, 1), (12, 13), (16_385, 0)] {
            for blocked in [false, true] {
                assert_eq!(dispatch(total, served, blocked, 1, 0), Stop);
            }
        }
        for served in [0, 1, 16_383] {
            assert_eq!(dispatch(16_384, served, true, u64::MAX, 1), WaitForChange);
        }
    }

    #[test]
    fn a_partial_window_measures_time_since_service() {
        assert_eq!(dispatch(4, 0, false, 0, 60_000), Initial);
        assert_eq!(dispatch(4, 1, false, 0, 60_000), Wait(60_000));
        assert_eq!(dispatch(4, 1, false, 59_999, 60_000), Wait(1));
        assert_eq!(dispatch(4, 3, false, 60_000, 60_000), Stalled);
        assert_eq!(dispatch(4, 3, false, u64::MAX, 0), Stalled);
    }

    #[test]
    fn relay_pause_and_file_stall_share_one_deadline() {
        use super::relay_dispatch_after as after;
        assert_eq!(after(3, 0, false, 0, 60, 10), Wait(10));
        assert_eq!(after(3, 1, false, 2, 60, 10), Wait(58));
        assert_eq!(after(3, 1, false, 59, 60, 10), Wait(10));
        assert_eq!(after(3, 1, false, 60, 60, 10), Wait(10));
        assert_eq!(after(3, 1, false, 60, 60, 0), Stalled);
        assert_eq!(after(3, 1, true, 60, 60, 10), WaitForChange);
        assert_eq!(after(3, 3, false, 0, 60, 10), Stop);
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Window {
    pub pieces: u8,
    pub timeout_ms: u32,
}

/// One initial request per eligible replica. A sole replica may overlap
/// adjacent blocks only once authenticated bytes from it were written.
/// A cooling route remains a last resort, never a parallelism bonus.
pub fn recovery_slots(available: u8, ready: u8, proven: bool, parallel: bool) -> u8 {
    if available == 0 || available > 2 || ready > available || proven && ready == 0 {
        return 0;
    }
    if parallel && (ready == 2 || proven) {
        2
    } else {
        1
    }
}

#[test]
fn a_single_warmed_replica_can_fill_the_two_read_window() {
    for parallel in [false, true] {
        for proven in [false, true] {
            let plan = |available, ready| recovery_slots(available, ready, proven, parallel);
            assert_eq!(plan(0, 0), 0);
            assert_eq!(plan(3, 1), 0);
            assert_eq!(plan(1, 2), 0);
            assert_eq!(plan(1, 0), u8::from(!proven));
            assert_eq!(plan(1, 1), 1 + u8::from(proven && parallel));
            assert_eq!(plan(2, 1), plan(1, 1));
            assert_eq!(plan(2, 2), 1 + u8::from(parallel));
        }
    }
}

/// Plan once per offer using the largest sealed piece. Bound the total
/// response buffers across all providers, including overlapping hedges.
/// The caller may impose a tighter limit (for example one paced IMAP read).
pub fn plan(sealed_bytes: u64, remaining_ms: u64, available_slots: u64) -> Option<Window> {
    if sealed_bytes == 0
        || sealed_bytes > MAX_SEALED_BYTES
        || remaining_ms == 0
        || available_slots == 0
    {
        return None;
    }
    let pieces = available_slots
        .min(MAX_IN_FLIGHT)
        .min(MAX_SEALED_BYTES / sealed_bytes);
    Some(Window {
        pieces: pieces as u8,
        timeout_ms: remaining_ms.min(MAX_ATTEMPT_MS) as u32,
    })
}

/// One SMTP or XMPP command keeps the original plan through preparation,
/// pacing, submission and acknowledgement. Zero retires this attempt.
pub fn attempt_left(opened_ms: u64, observed_ms: u64, now_ms: u64, timeout_ms: u64) -> u32 {
    if opened_ms > observed_ms || observed_ms > now_ms || timeout_ms > MAX_ATTEMPT_MS {
        return 0;
    }
    timeout_ms.saturating_sub(now_ms - opened_ms) as u32
}

#[test]
fn handoff_never_renews_a_plan_or_adds_to_the_absolute_clock() {
    let budget = u64::from(plan(1, 200_000, 1).unwrap().timeout_ms);
    assert_eq!(attempt_left(1000, 1000, 1000, budget), 60_000);
    assert_eq!(attempt_left(1000, 60_998, 60_999, budget), 1);
    assert_eq!(attempt_left(1000, 60_998, 61_000, budget), 0);
    assert_eq!(attempt_left(1000, 2000, 1999, budget), 0);
    assert_eq!(attempt_left(1000, 999, 1001, budget), 0);
    assert_eq!(attempt_left(1000, 1000, 1001, budget + 1), 0);
    assert_eq!(attempt_left(1000, 1000, u64::MAX, budget), 0);
    assert_eq!(attempt_left(u64::MAX - 1, u64::MAX, u64::MAX, 2), 1);
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Submission {
    /// An encrypted relay PUT with a stable content address and read secret.
    ContentAddressed,
    /// An earlier submission may have reached a non-idempotent destination.
    Uncertain,
    /// A handoff is already known. Wait for the recipient's separate receipt.
    Accepted,
}

impl Submission {
    /// The initial attempt counts toward the limit. No action here implies
    /// that an expired, withdrawn or completed offer can be retried.
    pub fn retry_ms(self, attempts: u64, base_ms: u64) -> Option<u64> {
        if self != Self::ContentAddressed || !(1..5).contains(&attempts) {
            return None;
        }
        Some(base_ms.saturating_mul(1 << (attempts - 1)).min(600_000))
    }
}

/// Evidence for one exact submission under one account. The logical
/// object outlives a re-signed descriptor. Only the exact original can
/// own a handoff, even when both descriptors have the same object name.
#[derive(Clone, Copy, Debug, Default)]
pub struct Claim {
    pub exact: bool,
    pub related: bool,
    pub accepted: bool,
    pub scoped: bool,
    pub owner_matches: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClaimEvent {
    Inspect,
    Reserve,
    Acknowledge,
}

/// Stable command results. No result can confirm end-to-end file delivery.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
pub enum ClaimAction {
    Blocked = 0,
    Available = 1,
    Uncertain = 2,
    Accepted = 3,
    OtherBinding = 4,
    AppendClaim = 5,
    AppendAcceptance = 6,
}

impl Claim {
    pub fn decide(self, free: u64, event: ClaimEvent) -> ClaimAction {
        use ClaimAction::*;
        if (self.owner_matches && (!self.scoped || !self.exact))
            || (self.accepted && (!self.exact || !self.related))
        {
            return Blocked;
        }
        if !self.exact {
            if self.related {
                return OtherBinding;
            }
            return match event {
                ClaimEvent::Inspect => Available,
                ClaimEvent::Reserve if free >= (if self.scoped { 3 } else { 2 }) => AppendClaim,
                _ => Blocked,
            };
        }
        if self.scoped && !self.owner_matches {
            return OtherBinding;
        }
        if self.accepted {
            return Accepted;
        }
        match event {
            ClaimEvent::Acknowledge if self.related && free > 0 => AppendAcceptance,
            ClaimEvent::Acknowledge => Blocked,
            _ => Uncertain,
        }
    }
}

#[cfg(test)]
mod claim_tests {
    use super::{Claim, ClaimAction::*, ClaimEvent::*};

    #[test]
    fn exact_legacy_and_renewed_claims_prevent_another_submission() {
        let old = Claim {
            exact: true,
            ..Claim::default()
        };
        let renewed = Claim {
            related: true,
            ..Claim::default()
        };
        for event in [Reserve, Inspect] {
            assert_eq!(old.decide(9, event), Uncertain);
            assert_eq!(renewed.decide(9, event), OtherBinding);
        }
        assert_eq!(old.decide(9, Acknowledge), Blocked);
        assert_eq!(renewed.decide(9, Acknowledge), OtherBinding);
    }

    #[test]
    fn a_new_reservation_fits_all_proofs_or_writes_nothing() {
        let unscoped = Claim::default();
        let scoped = Claim {
            scoped: true,
            ..unscoped
        };
        assert_eq!(unscoped.decide(1, Reserve), Blocked);
        assert_eq!(unscoped.decide(2, Reserve), AppendClaim);
        assert_eq!(scoped.decide(2, Reserve), Blocked);
        assert_eq!(scoped.decide(3, Reserve), AppendClaim);
        assert_eq!(scoped.decide(0, Inspect), Available);
        assert_eq!(scoped.decide(3, Acknowledge), Blocked);
    }

    #[test]
    fn acceptance_cannot_cross_the_owning_pairing_or_replace_a_missing_claim() {
        let exact = Claim {
            exact: true,
            related: true,
            scoped: true,
            ..Claim::default()
        };
        assert_eq!(exact.decide(1, Acknowledge), OtherBinding);
        let owner = Claim {
            owner_matches: true,
            ..exact
        };
        assert_eq!(owner.decide(1, Acknowledge), AppendAcceptance);
        assert_eq!(owner.decide(0, Acknowledge), Blocked);
        assert_eq!(owner.decide(1, Inspect), Uncertain);
        let issued = Claim {
            accepted: true,
            ..owner
        };
        for event in [Inspect, Reserve, Acknowledge] {
            assert_eq!(issued.decide(0, event), Accepted);
            assert_eq!(
                Claim {
                    owner_matches: false,
                    ..issued
                }
                .decide(1, event),
                OtherBinding
            );
            assert_eq!(
                Claim {
                    exact: false,
                    ..issued
                }
                .decide(1, event),
                Blocked
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_empty_oversize_or_expired_work() {
        assert_eq!(plan(0, 100, 8), None);
        assert_eq!(plan(MAX_SEALED_BYTES + 1, 100, 8), None);
        assert_eq!(plan(u64::MAX, 100, 8), None);
        assert_eq!(plan(128, 0, 8), None);
        assert_eq!(plan(128, 100, 0), None);
    }

    #[test]
    fn the_live_window_accounts_for_sealed_bytes_and_expiry() {
        assert_eq!(
            plan(131_072 + 16, 90_000, 10),
            Some(Window {
                pieces: 8,
                timeout_ms: 60_000
            })
        );
        assert_eq!(
            plan(1_048_576 + 16, 10_000, 10),
            Some(Window {
                pieces: 3,
                timeout_ms: 10_000
            })
        );
        assert_eq!(plan(MAX_SEALED_BYTES, 1, u64::MAX).unwrap().pieces, 1);
        assert_eq!(plan(1, u64::MAX, 1).unwrap().pieces, 1);
        for bytes in (1..=MAX_SEALED_BYTES).step_by(1013) {
            let Window { pieces, .. } = plan(bytes, u64::MAX, u64::MAX).unwrap();
            assert!((1..=8).contains(&pieces));
            assert!(u64::from(pieces) * bytes <= MAX_SEALED_BYTES);
        }
    }

    #[test]
    fn only_a_content_addressed_submission_can_be_replayed() {
        for attempt in 0..=6 {
            for state in [Submission::Uncertain, Submission::Accepted] {
                assert_eq!(state.retry_ms(attempt, 60_000), None);
            }
        }
        let blob = Submission::ContentAddressed;
        assert_eq!(blob.retry_ms(0, 1000), None);
        assert_eq!(blob.retry_ms(1, 60_000), Some(60_000));
        assert_eq!(blob.retry_ms(2, 60_000), Some(120_000));
        assert_eq!(blob.retry_ms(3, 60_000), Some(240_000));
        assert_eq!(blob.retry_ms(4, 60_000), Some(480_000));
        assert_eq!(blob.retry_ms(4, u64::MAX), Some(600_000));
        assert_eq!(blob.retry_ms(5, 0), None);
        assert_eq!(blob.retry_ms(u64::MAX, 1000), None);
    }
}
