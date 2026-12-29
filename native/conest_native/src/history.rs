//! V1 uses only scalars. No pointers, heap allocations or persistent handles.
//! Each command is bounded and non-blocking, suitable for a Dart leaf call.
use conest_core::history::{Action, Page, Queue, Request, before};

/// Bit 0 requests continuation. Bits 1 and 2 mean cursor present and
/// cursor validated respectively. One leaf call per negotiated page.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_inbound_v1(
    rows: i64,
    characters: i64,
    limit: i64,
    flags: i64,
) -> i64 {
    let (Ok(rows), Ok(characters), Ok(limit), 0..=7) = (
        u64::try_from(rows),
        u64::try_from(characters),
        u64::try_from(limit),
        flags,
    ) else {
        return -1;
    };
    let cursor = match flags & 6 {
        0 => None,
        2 => Some(false),
        6 => Some(true),
        _ => return -1,
    };
    i64::from(conest_core::history::admit_tagged(
        rows,
        characters,
        limit,
        flags & 1 != 0,
        cursor,
    ))
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_history_progress_v1(
    taken: i64,
    rows: i64,
    saved: i64,
    advances: i64,
) -> i64 {
    let (Ok(taken), Ok(rows), 0..=1, 0..=1) =
        (u64::try_from(taken), u64::try_from(rows), saved, advances)
    else {
        return -1;
    };
    conest_core::history::progress(taken, rows, saved == 1, advances == 1) as i64
}

#[test]
fn progress_refuses_invalid_flags_and_never_wraps() {
    let charge = conest_history_progress_v1;
    assert_eq!(charge(499, 0, 0, 1), 500);
    assert_eq!(charge(499, 0, 0, 0), 499);
    assert_eq!(charge(499, 100, 1, 1), 599);
    assert_eq!(charge(i64::MAX, i64::MAX, 1, 1), 5000);
    assert_eq!(charge(-1, 0, 0, 1), -1);
    assert_eq!(charge(0, -1, 0, 1), -1);
    assert_eq!(charge(0, 0, 2, 1), -1);
    assert_eq!(charge(0, 0, 1, 2), -1);
}

#[test]
fn tagged_frames_never_treat_an_invalid_cursor_as_absent() {
    let frame = conest_history_inbound_v1;
    assert_eq!(frame(0, 0, 50, 0), 1);
    assert_eq!(frame(0, 0, 50, 1), 0);
    assert_eq!(frame(1, 1, 50, 2), 0);
    assert_eq!(frame(1, 1, 50, 4), -1);
    assert_eq!(frame(1, 1, 50, 8), -1);
    assert_eq!(frame(1, -1, 50, 0), -1);
    assert_eq!(frame(1, 49152, 50, 7), 1);
    assert_eq!(frame(1, 49153, 50, 7), 0);
    assert_eq!(frame(65537, 1, 50, 7), 0);
}

/// Bits 0..1 identify admissible subjects. Bit 2 permits the complete
/// envelope. Without it only a fresh digest may carry any selected rows.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_metadata_v1(
    chats: i64,
    saved: i64,
    eligible: i64,
    flags: i64,
) -> i64 {
    let (Ok(chats), Ok(saved), Ok(eligible), 0..=7) = (
        u16::try_from(chats),
        u16::try_from(saved),
        u16::try_from(eligible),
        flags,
    ) else {
        return -1;
    };
    let Some(plan) = conest_core::history::Metadata::plan(
        chats,
        saved,
        eligible,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
    ) else {
        return -1;
    };
    i64::from(plan.messages) | i64::from(plan.saved) << 1 | i64::from(plan.complete) << 2
}

#[test]
fn metadata_keeps_only_permitted_parts_of_a_digest() {
    let plan = conest_history_metadata_v1;
    assert_eq!(plan(1, 1, 1, 7), 7);
    assert_eq!(plan(1, 1, 1, 6), 2);
    assert_eq!(plan(1, 1, 1, 2), 0);
    assert_eq!(plan(1, 1, 0, 7), 2);
    assert_eq!(plan(2, 1, 1, 7), 3);
    assert_eq!(plan(1, 1, -1, 7), -1);
    assert_eq!(plan(65537, 1, 1, 7), -1);
    assert_eq!(plan(1, 1, 1, 8), -1);
}

fn encode(action: Action) -> i64 {
    match action {
        Action::Ignore => 0,
        Action::Advance => 1,
        Action::Complete => 2,
        Action::PersistNext => 3,
        Action::PersistLast => 4,
        Action::Retry => 5,
        Action::Cancel => 6,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_history_step_v1(
    op: i64,
    a: i64,
    b: i64,
    c: i64,
    d: i64,
    e: i64,
    f: i64,
) -> i64 {
    if op == 0 {
        return 1;
    }
    if op == 5 {
        return before(a, b, c).into();
    }
    if [a, b, c, d, e, f].iter().any(|v| *v < 0) {
        return -1;
    }
    let queue = Queue {
        active: a as usize,
        waiting: b as usize,
    };
    let request = Request {
        generation: a as u64,
        attempt: b as u32,
        pending: c as u64,
    };
    match op {
        1 => request.next_generation().map_or(-1, |v| v as i64),
        2 => queue.admit(c as usize) as i64,
        3 => queue.ready() as i64,
        4 => Queue::deferred_capacity(a as usize, b as usize) as i64,
        6 if b <= 3 => encode(request.timeout(d != 0, e != 0)),
        7 if f < 32 => encode(request.prepare(Page {
            rows: d as usize,
            taken: e as usize,
            saved: f & 1 != 0,
            crossed: f & 2 != 0,
            valid_more: f & 4 != 0,
            terminal: f & 8 != 0,
            changed: f & 16 != 0,
        })),
        8 => encode(request.persisted(d as u64, e as u64, f & 1 != 0, f & 2 != 0)),
        9 if b <= 3 => encode(request.recover(d, e != 0, f != 0)),
        10 => queue.late_reply(c != 0, d != 0).into(),
        11 => request.can_reply(d as u64).into(),
        _ => -1,
    }
}

#[cfg(test)]
mod tests {
    use super::conest_history_step_v1 as step;
    #[test]
    fn v1_contract() {
        assert_eq!(step(0, 0, 0, 0, 0, 0, 0), 1);
        assert_eq!(step(1, i64::MAX, 0, 0, 0, 0, 0), -1);
        assert_eq!(step(5, -2, -1, 1, 0, 0, 0), 1);
        assert_eq!(step(7, 3, 1, 0, 2, 2, 25), 4);
        assert_eq!(step(8, 3, 1, 10, 3, 10, 3), 2);
        assert_eq!(step(8, 3, 1, 10, 4, 10, 3), 0);
        assert_eq!(step(11, 3, 0, 0, 2, 0, 0), 0);
        assert_eq!(step(12, 0, 0, 0, 0, 0, 0), -1);
    }
}

/// An additive endpoint so deployed history-v1 binaries keep their exact
/// command set. -1 rejects a malformed batch. Values <= -2 encode the
/// inclusive expiry bound. Otherwise the low byte gives the page count.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_service_v1(
    now: i64,
    oldest: i64,
    used: i64,
    limit: i64,
    requested: i64,
) -> i64 {
    use conest_core::history::{Service, service};
    if now < 0 || oldest < 0 {
        return -1;
    }
    match service(
        now as u64,
        oldest as u64,
        used as u64,
        limit as u64,
        requested as u64,
    ) {
        None => -1,
        Some(Service::ExpireThrough(bound)) => -(bound as i64) - 2,
        Some(Service::Offer {
            pages,
            retry_seconds,
        }) => (i64::from(retry_seconds) << 8) | i64::from(pages),
    }
}

#[cfg(test)]
mod serving_tests {
    use super::conest_history_service_v1 as step;
    #[test]
    fn accepts_only_bounded_service_commands() {
        assert_eq!(step(-1, 0, 0, 300, 1), -1);
        assert_eq!(step(0, 0, 0, 300, -1), -1);
        assert_eq!(step(0, 0, 299, 300, 32), (3600 << 8) | 1);
        assert_eq!(step(3_600_000_000, 0, 12, 300, 32), -2);
        assert_eq!(step(i64::MAX, 0, 12, 300, 32), -i64::MAX + 3_599_999_998);
    }
}

/// Nonzero slots are contiguous. Each carries age in microseconds followed
/// by an issue flag, a live-permission flag and the two-bit attempt count.
/// The answer carries the next timer delay above four two-bit decisions.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_window_v1(timeout_us: i64, a: i64, b: i64, c: i64, d: i64) -> i64 {
    use conest_core::history::{ACTIVE, PullAction, PullSlot, pull_window};
    let mut slots = [PullSlot::default(); ACTIVE];
    let mut len = 0;
    for (i, word) in [a, b, c, d].into_iter().enumerate() {
        if word == 0 {
            continue;
        }
        if i != len || word < 0 || (word >> 4) > timeout_us {
            return -1;
        }
        slots[i] = PullSlot {
            age_us: (word >> 4) as u64,
            attempt: (word & 3) as u32,
            eligible: word & 4 != 0,
            issue: word & 8 != 0,
        };
        len += 1;
    }
    let Some(plan) = pull_window(&slots[..len], timeout_us as u64) else {
        return -1;
    };
    let mut bits = (plan.wake_us.unwrap_or(0) as i64) << 8;
    for (i, action) in plan.actions.into_iter().enumerate() {
        let code = match action {
            PullAction::Wait => 0,
            PullAction::Retry => 1,
            PullAction::Cancel => 2,
            PullAction::Issue => 3,
        };
        bits |= code << (2 * i);
    }
    bits
}

#[cfg(test)]
mod window_tests {
    use super::conest_history_window_v1 as window;

    #[test]
    fn exact_window_and_malformed_words() {
        assert_eq!(window(10, 0, 0, 0, 0), 0);
        assert_eq!(window(10, 165, 167, 13, 149), 256 + 1 + 8 + 48);
        assert_eq!(window(10, 165, 0, 149, 0), -1);
        assert_eq!(window(10, 165, 14, 0, 0), -1);
        assert_eq!(window(10, 165, -1, 0, 0), -1);
        assert_eq!(window(10, 181, 0, 0, 0), -1);
        assert_eq!(window(10, 4, 0, 0, 0), -1);
        assert_eq!(window(-1, 0, 0, 0, 0), -1);
    }
}

/// Low nine bits carry the number of direct/group slots, bit nine reserves
/// Saved. The remaining bits are a raw local position, never a peer id.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_digest_v1(
    rows: i64,
    current: i64,
    resume: i64,
    age_ms: i64,
    flags: i64,
) -> i64 {
    let (Ok(rows), Ok(current), Ok(resume)) = (
        u32::try_from(rows),
        u32::try_from(current),
        u32::try_from(resume),
    ) else {
        return -1;
    };
    if age_ms < -1 || !(0..=3).contains(&flags) {
        return -1;
    }
    let window = conest_core::history::digest_window(
        rows,
        current,
        resume,
        u64::try_from(age_ms).ok(),
        flags & 1 != 0,
        flags & 2 != 0,
    );
    i64::from(window.start) << 10 | i64::from(window.saved) << 9 | window.slots as i64
}

#[cfg(test)]
mod digest_tests {
    use super::conest_history_digest_v1 as plan;

    #[test]
    fn digest_offsets_and_flags_are_checked_before_narrowing() {
        assert_eq!(plan(1000, 1, 500, -1, 3), (500 << 10) | 767);
        assert_eq!(plan(1000, 1, 500, 300, 1), (1 << 10) | 256);
        assert_eq!(plan(1000, 1, 500, -1, 2), 512);
        assert_eq!(plan(0, 1, 500, -1, 0), 0);
        assert_eq!(plan(0, 0, 0, -2, 1), -1);
        assert_eq!(plan(0, 0, 0, -1, 4), -1);
        for value in [-1, 1 << 32, i64::MAX] {
            assert_eq!(plan(value, 0, 0, 0, 1), -1);
            assert_eq!(plan(0, value, 0, 0, 1), -1);
            assert_eq!(plan(0, 0, value, 0, 1), -1);
        }
    }
}

/// A zero decision leaves the existing timer unchanged. The low bit marks
/// a replacement. Remaining bits are whole seconds until retry.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_wait_v1(seconds: i64, flags: i64) -> i64 {
    use conest_core::history::{Wait, defer};
    if !(0..16).contains(&flags) {
        return -1;
    }
    match defer(
        seconds,
        flags & 1 != 0,
        flags & 2 != 0,
        flags & 4 != 0,
        flags & 8 != 0,
    ) {
        None => 0,
        Some(Wait::Start(s)) => i64::from(s) << 1,
        Some(Wait::Replace(s)) => i64::from(s) << 1 | 1,
    }
}

/// A row count of -1 checks the lifetime alone before dispatch. Invalid
/// counters must never masquerade as an empty page or an unlimited cap.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_late_v1(
    age_us: i64,
    elapsed_us: i64,
    ttl_us: i64,
    rows: i64,
    page_limit: i64,
    taken: i64,
    flags: i64,
) -> i64 {
    use conest_core::history::{LatePage, late_admission};
    if !(0..4).contains(&flags) || rows < -1 || page_limit < 0 || taken < 0 {
        return -1;
    }
    let page = (rows >= 0).then_some(LatePage {
        rows: rows as u64,
        page_limit: page_limit as u64,
        taken: taken as u64,
        terminal: flags & 1 != 0,
        saved: flags & 2 != 0,
    });
    late_admission(age_us, elapsed_us, ttl_us, page).into()
}

#[cfg(test)]
mod deferred_tests {
    use super::{conest_history_late_v1 as late, conest_history_wait_v1 as wait};

    #[test]
    fn deferred_sentinels_and_invalid_inputs() {
        assert_eq!(wait(i64::MAX, 6), 7201);
        assert_eq!(wait(i64::MIN, 1), 20);
        assert_eq!(wait(900, 15), 0);
        assert_eq!(wait(90, 16), -1);
        assert_eq!(late(0, 0, 1, -1, 0, 0, 0), 1);
        assert_eq!(late(0, 0, 1, 1, 1, 499, 1), 1);
        assert_eq!(late(0, 0, 1, 1, 1, 500, 1), 0);
        assert_eq!(late(0, 0, 1, 1, 1, 500, 3), 1);
        assert_eq!(late(0, 0, 1, -2, 0, 0, 0), -1);
        assert_eq!(late(0, 0, 1, 1, 1, 0, 4), -1);
        assert_eq!(late(0, 0, 1, 1, 1, -1, 1), -1);
    }
}

/// Zero refuses the wait. Positive values are the attempt to issue when
/// the timer fires, subject to all current peer and cursor checks.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_cursor_v1(attempt: i64, held: i64, taken: i64, flags: i64) -> i64 {
    use conest_core::history::cursor_retry;
    let (Ok(attempt), Ok(held), Ok(taken)) =
        (attempt.try_into(), held.try_into(), taken.try_into())
    else {
        return 0;
    };
    if !(0..4).contains(&flags) {
        return 0;
    }
    cursor_retry(attempt, held, taken, flags & 1 != 0, flags & 2 != 0).map_or(0, i64::from)
}

#[test]
fn cursor_retry_refuses_unrepresentable_counts_and_unknown_flags() {
    let retry = conest_history_cursor_v1;
    assert_eq!(retry(2, 2, 500, 1), 3);
    assert_eq!(retry(2, -1, 0, 1), 0);
    assert_eq!(retry(2, 2, -1, 1), 0);
    assert_eq!(retry((1 << 32) + 1, 2, 0, 1), 0);
    assert_eq!(retry(1, 2, 0, 2), 0);
    assert_eq!(retry(1, 2, 0, 4), 0);
}

/// Return the same action codes as history step 9. Malformed input cancels
/// this particular journal entry, preserving other independent requests.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_restore_v1(
    generation: i64,
    attempt: i64,
    taken: i64,
    sent_us: i64,
    checkpoint_us: i64,
    now_us: i64,
    flags: i64,
) -> i64 {
    use conest_core::history::JournalTurn;
    let (Ok(generation), Ok(attempt), Ok(taken), Ok(sent_us), Ok(checkpoint_us), Ok(now_us)) = (
        generation.try_into(),
        attempt.try_into(),
        taken.try_into(),
        sent_us.try_into(),
        checkpoint_us.try_into(),
        now_us.try_into(),
    ) else {
        return encode(Action::Cancel);
    };
    if !(0..128).contains(&flags) {
        return encode(Action::Cancel);
    }
    let turn = JournalTurn {
        generation,
        attempt,
        taken,
        sent_us,
        saved: flags & 1 != 0,
        issue: flags & 2 != 0,
        cursor: flags & 4 != 0,
        tagged: flags & 8 != 0,
    };
    encode(turn.restore(
        checkpoint_us,
        now_us,
        flags & 16 != 0,
        flags & 32 != 0,
        flags & 64 != 0,
    ))
}

#[test]
fn journal_never_narrows_malformed_attempts_or_negative_times() {
    let restore = conest_history_restore_v1;
    assert_eq!(restore(1, 1, 0, 1, 1, 1, 80), 5);
    assert_eq!(restore(1, 1, 0, 1, 1, 1, 16), 0);
    assert_eq!(restore(1, 1, 0, 1, 1, 1, 88), 6);
    assert_eq!(restore(1, 1, 0, 1, 1, 1, 128 + 80), 6);
    assert_eq!(restore(1, (1 << 32) + 1, 0, 1, 1, 1, 80), 6);
    assert_eq!(restore(1, 1, 0, -1, 1, 1, 80), 6);
    assert_eq!(restore(1, 1, -1, 1, 1, 1, 80), 6);
}

/// 0 stops before this row, 1 advances only the cursor. Otherwise the
/// result charges the exact escaped bytes, including any array separator.
/// A reserve of -1 denotes initial assembly. All counts are full-width.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_row_v1(
    used_chars: i64,
    payload: i64,
    reserved: i64,
    chars: i64,
    quoted: i64,
    header: i64,
    skipped: i64,
) -> i64 {
    use conest_core::history::{PageBudget, RowAction};
    if reserved < -1 || !(0..=1).contains(&skipped) {
        return 0;
    }
    let (Ok(used_chars), Ok(payload), Ok(chars), Ok(quoted), Ok(header)) = (
        used_chars.try_into(),
        payload.try_into(),
        chars.try_into(),
        quoted.try_into(),
        header.try_into(),
    ) else {
        return 0;
    };
    let frame = PageBudget {
        chars: used_chars,
        payload,
        reserved: reserved.try_into().ok(),
    };
    match frame.consider(chars, quoted, header, skipped != 0) {
        RowAction::Stop => 0,
        RowAction::Skip => 1,
        RowAction::Include(bytes) if bytes <= i64::MAX as u64 - payload => bytes as i64,
        RowAction::Include(_) => 0,
    }
}

#[test]
fn outbound_row_abi_counts_full_width_bytes_and_rejects_bad_limits() {
    let row = conest_history_row_v1;
    assert_eq!(row(0, 0, -1, 3, 5, 0, 0), 5);
    assert_eq!(row(0, 0, -1, 50_000, 0, 0, 0), 1);
    assert_eq!(row(1, 3, 15, 3, 5, 6, 0), 6);
    assert_eq!(row(1, 3, 15, 3, 5, 7, 0), 0);
    assert_eq!(row(1, 3, 15, 50_000, 0, 6, 0), 0);
    assert_eq!(row(1, 3, 15, 50_000, 0, 6, 1), 1);
    assert_eq!(row(0, 0, -2, 3, 5, 0, 0), 0);
    assert_eq!(row(0, 0, -1, 3, -1, 0, 0), 0);
    assert_eq!(row(0, 0, -1, 3, 5, 0, 2), 0);
    assert_eq!(row(1 << 32, 0, -1, 3, 5, 0, 0), 0);
    assert_eq!(row(1, i64::MAX, -1, 3, 5, 0, 0), 0);
}

/// Return a FIFO mask for up to 32 offered chat names. Contact identifiers
/// and the authenticated journal never cross this interface.
#[unsafe(no_mangle)]
pub extern "C" fn conest_history_backlog_v1(
    active: i64,
    waiting: i64,
    eligible: i64,
    occupied: i64,
    matching: i64,
    saved: i64,
    origin: i64,
) -> i64 {
    use conest_core::history::BacklogOrigin::*;
    let origin = match origin {
        0 => Catalog,
        1 => Checkpoint,
        2 => Legacy,
        _ => return -1,
    };
    let (Ok(active), Ok(waiting), Ok(eligible), Ok(occupied), Ok(matching), Ok(saved)) = (
        usize::try_from(active),
        usize::try_from(waiting),
        u32::try_from(eligible),
        u32::try_from(occupied),
        u32::try_from(matching),
        u32::try_from(saved),
    ) else {
        return -1;
    };
    Queue { active, waiting }
        .select(origin, eligible, occupied, matching, saved)
        .map_or(-1, i64::from)
}

#[test]
fn backlog_masks_are_unsigned_and_never_partially_accepted() {
    let select = conest_history_backlog_v1;
    assert_eq!(select(4, 250, 15, 2, 0, 0, 0), 5);
    assert_eq!(select(4, 250, 15, 2, 14, 0, 1), 12);
    assert_eq!(select(4, 250, 15, 2, 14, 8, 2), 8);
    assert_eq!(select(0, 0, 1 << 31, 0, 0, 0, 0), 1 << 31);
    assert_eq!(select(0, 0, 1 << 32, 0, 0, 0, 0), -1);
    assert_eq!(select(0, 0, -1, 0, 0, 0, 0), -1);
    assert_eq!(select(0, 0, 1, 0, 0, 0, 3), -1);
    assert_eq!(select(5, 0, 1, 0, 0, 0, 0), -1);
}
