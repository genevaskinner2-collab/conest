//! Linked-device pull scheduling. The caller supplies one authenticated peer
//! and stores the returned state in its encrypted snapshot. No I/O or clocks.

pub const ACTIVE: usize = 4;
pub const CHATS: usize = 256;
pub const ATTEMPTS: u32 = 3;
pub const PAGE_ROWS: usize = 50;
pub const SAVED_ROWS: usize = 5000;
pub const DIRECT_ROWS: usize = 500;

/// FIFO positions, scoped to one device. The opaque chat keys remain with
/// the caller. A blocked head can never take more than one of four slots.
#[derive(Clone, Copy, Debug, Default)]
pub struct Queue {
    pub active: usize,
    pub waiting: usize,
}

impl Queue {
    pub fn admit(self, incoming: usize) -> usize {
        CHATS
            .saturating_sub(self.active.saturating_add(self.waiting))
            .min(incoming)
    }

    pub fn ready(self) -> usize {
        ACTIVE.saturating_sub(self.active).min(self.waiting)
    }

    pub fn deferred_capacity(total: usize, peer: usize) -> usize {
        64usize
            .saturating_sub(total)
            .min(8usize.saturating_sub(peer))
    }

    pub fn late_reply(self, single_first: bool, eligible: bool) -> bool {
        single_first && eligible && self.active == 0 && self.waiting == 0
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Request {
    pub generation: u64,
    pub attempt: u32,
    pub pending: u64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Action {
    Ignore,
    Advance,
    Complete,
    PersistNext,
    PersistLast,
    Retry,
    Cancel,
}

#[derive(Clone, Copy, Debug)]
pub struct Page {
    pub rows: usize,
    pub taken: usize,
    pub saved: bool,
    pub crossed: bool,
    pub valid_more: bool,
    pub terminal: bool,
    pub changed: bool,
}

impl Request {
    /// Persist the original request, never a speculative next cursor.
    /// On restart, reissue only under the same authorization and scope.
    pub fn recover(self, age_ms: i64, current: bool, permitted: bool) -> Action {
        if !current
            || !(0..86_400_000).contains(&age_ms)
            || !(1..=ATTEMPTS).contains(&self.attempt)
            || self.generation == 0
        {
            Action::Cancel
        } else if !permitted {
            Action::Ignore
        } else {
            Action::Retry
        }
    }

    pub fn next_generation(self) -> Option<u64> {
        self.generation
            .checked_add(1)
            .filter(|v| *v <= i64::MAX as u64)
    }

    pub fn timeout(self, due: bool, eligible: bool) -> Action {
        if !eligible {
            Action::Cancel
        } else if !due {
            Action::Ignore
        } else if self.attempt < ATTEMPTS {
            Action::Retry
        } else {
            Action::Cancel
        }
    }

    pub fn prepare(self, page: Page) -> Action {
        let cap = if page.saved { SAVED_ROWS } else { DIRECT_ROWS };
        let exhausted = page.taken >= cap;
        let dirty = self.pending != 0 || page.changed;
        if page.crossed || page.rows > 2 * PAGE_ROWS {
            return if exhausted && !dirty {
                Action::Cancel
            } else {
                Action::Ignore
            };
        }
        if exhausted || page.terminal {
            if dirty {
                Action::PersistLast
            } else {
                Action::Complete
            }
        } else if page.valid_more {
            if dirty {
                Action::PersistNext
            } else {
                Action::Advance
            }
        } else {
            Action::Ignore
        }
    }

    /// The envelope was already in flight before a newer local request.
    /// No legacy payload can have been a reply to that newer generation.
    pub fn can_reply(self, at_dispatch: u64) -> bool {
        self.generation != 0 && self.generation <= at_dispatch
    }

    pub fn persisted(self, generation: u64, marker: u64, current: bool, last: bool) -> Action {
        if !current || self.pending == 0 || self.pending != marker || generation != self.generation
        {
            Action::Ignore
        } else if last {
            Action::Complete
        } else {
            Action::Advance
        }
    }
}

/// Compare the original wire time and UTF-16 id order before clamping time.
pub fn before(timestamp: i64, bound: i64, id_order: i64) -> bool {
    timestamp < bound || (timestamp == bound && id_order < 0)
}

#[cfg(test)]
mod tests {
    use super::*;
    const R: Request = Request {
        generation: 7,
        attempt: 1,
        pending: 42,
    };
    const P: Page = Page {
        rows: 1,
        taken: 20,
        saved: true,
        crossed: false,
        valid_more: false,
        terminal: true,
        changed: false,
    };
    #[test]
    fn replay_of_failed_terminal_still_requires_exact_write() {
        let q = Queue {
            active: 4,
            waiting: 1,
        };
        assert_eq!(q.ready(), 0);
        assert_eq!(R.prepare(P), Action::PersistLast);
        for (generation, marker, allowed) in [(6, 42, true), (7, 41, true), (7, 42, false)] {
            assert_eq!(
                R.persisted(generation, marker, allowed, true),
                Action::Ignore
            );
        }
        assert_eq!(R.persisted(7, 42, true, true), Action::Complete);
        assert_eq!(Queue { active: 3, ..q }.ready(), 1);
    }
    #[test]
    fn fifo_is_bounded_and_timed_out_work_yields() {
        let q = Queue {
            active: 3,
            waiting: 252,
        };
        assert_eq!(q.admit(1000), 1);
        assert_eq!(q.ready(), 1);
        assert!(!q.late_reply(true, true));
        assert!(Queue::default().late_reply(true, true));
        assert_eq!(Queue::deferred_capacity(64, 0), 0);
        assert_eq!(Queue::deferred_capacity(60, 7), 1);
        assert_eq!(R.timeout(false, true), Action::Ignore);
        assert_eq!(R.timeout(true, true), Action::Retry);
        assert_eq!(R.timeout(false, false), Action::Cancel);
        assert_eq!(
            Request { attempt: 3, ..R }.timeout(true, true),
            Action::Cancel
        );
        assert_eq!(R.next_generation(), Some(8));
        assert!(!R.can_reply(6));
        assert!(R.can_reply(7));
        assert!(R.can_reply(9));
    }
    #[test]
    fn recovery_needs_a_current_durable_request() {
        assert_eq!(R.recover(1, true, true), Action::Retry);
        assert_eq!(R.recover(1, true, false), Action::Ignore);
        assert_eq!(R.recover(1, false, true), Action::Cancel);
        assert_eq!(R.recover(86_400_000, true, true), Action::Cancel);
        assert_eq!(R.recover(-1, true, true), Action::Cancel);
    }
    #[test]
    fn strict_order_and_limits() {
        assert!(!before(10, 10, 0));
        assert!(!before(11, 10, -1));
        assert!(before(10, 10, -1));
        assert!(before(9, 10, 1));
        assert_eq!(R.prepare(Page { crossed: true, ..P }), Action::Ignore);
        let clean = Request { pending: 0, ..R };
        let next = Page {
            terminal: false,
            valid_more: true,
            ..P
        };
        assert_eq!(clean.prepare(next), Action::Advance);
        assert_eq!(R.prepare(next), Action::PersistNext);
        assert_eq!(
            R.prepare(Page {
                taken: 5000,
                ..next
            }),
            Action::PersistLast
        );
        assert_eq!(
            clean.prepare(Page {
                taken: 500,
                saved: false,
                ..next
            }),
            Action::Complete
        );
        assert_eq!(R.prepare(Page { rows: 101, ..next }), Action::Ignore);
    }
}

/// Serving is limited separately from the byte budget. One call plans a
/// bounded batch of chats. The encrypted journal retains ascending UTC
/// microseconds. A clock correction cannot make a newer debit expire first.
pub const HOURLY_PAGES: u64 = 300;
const HOUR_US: u64 = 3_600_000_000;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Service {
    ExpireThrough(u64),
    Offer { pages: u8, retry_seconds: u16 },
}

pub fn service(now: u64, oldest: u64, used: u64, limit: u64, requested: u64) -> Option<Service> {
    if used > HOURLY_PAGES || limit > HOURLY_PAGES || !(1..=32).contains(&requested) {
        return None;
    }
    let age = now.saturating_sub(oldest);
    if used != 0 && age >= HOUR_US {
        return Some(Service::ExpireThrough(now - HOUR_US));
    }
    let pages = requested.min(limit.saturating_sub(used));
    let seconds = if used == 0 && pages == 0 {
        60
    } else if used == 0 {
        3600
    } else {
        (HOUR_US - age).div_ceil(1_000_000).max(10)
    };
    Some(Service::Offer {
        pages: pages as u8,
        retry_seconds: seconds as u16,
    })
}

#[cfg(test)]
mod serving_tests {
    use super::*;
    #[test]
    fn exact_boundary_rollback_zero_and_partial_burst() {
        let offer = |pages, retry_seconds| {
            Some(Service::Offer {
                pages,
                retry_seconds,
            })
        };
        assert_eq!(service(0, 0, 0, 0, 2), offer(0, 60));
        assert_eq!(service(0, 0, 0, 300, 32), offer(32, 3600));
        assert_eq!(service(100_000_001, 0, 298, 300, 7), offer(2, 3500));
        assert_eq!(service(0, 1, 300, 300, 1), offer(0, 3600));
        assert_eq!(service(HOUR_US - 1, 0, 300, 300, 1), offer(0, 10));
        assert_eq!(
            service(HOUR_US + 5, 5, 300, 300, 1),
            Some(Service::ExpireThrough(5))
        );
        assert_eq!(service(0, 0, 301, 300, 1), None);
        assert_eq!(service(0, 0, 0, 301, 1), None);
        assert_eq!(service(0, 0, 0, 300, 33), None);
    }
}

/// One ordinary pull window, including requests restored from a checkpoint.
/// A committed next cursor issues immediately without charging a retry.
/// Other requests retain their original age even if a sibling slot changed.
#[derive(Clone, Copy, Debug, Default)]
pub struct PullSlot {
    pub age_us: u64,
    pub attempt: u32,
    pub eligible: bool,
    pub issue: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum PullAction {
    #[default]
    Wait,
    Retry,
    Cancel,
    Issue,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct PullPlan {
    pub actions: [PullAction; ACTIVE],
    /// Earliest remaining deadline. New sends arm their own normal timeout.
    pub wake_us: Option<u64>,
}

pub const MAX_PULL_TIMEOUT_US: u64 = 86_400_000_000;

pub fn pull_window(slots: &[PullSlot], timeout_us: u64) -> Option<PullPlan> {
    if slots.len() > ACTIVE || !(1..=MAX_PULL_TIMEOUT_US).contains(&timeout_us) {
        return None;
    }
    let mut result = PullPlan::default();
    for (index, slot) in slots.iter().enumerate() {
        if !(1..=ATTEMPTS).contains(&slot.attempt) || (slot.issue && slot.attempt != 1) {
            return None;
        }
        let action = if !slot.eligible {
            PullAction::Cancel
        } else if slot.issue {
            PullAction::Issue
        } else if slot.age_us < timeout_us {
            let left = timeout_us - slot.age_us;
            result.wake_us = Some(result.wake_us.map_or(left, |old| old.min(left)));
            PullAction::Wait
        } else if slot.attempt < ATTEMPTS {
            PullAction::Retry
        } else {
            PullAction::Cancel
        };
        result.actions[index] = action;
    }
    Some(result)
}

#[cfg(test)]
mod pull_tests {
    use super::{PullAction::*, *};

    fn sent(age_us: u64, attempt: u32) -> PullSlot {
        PullSlot {
            age_us,
            attempt,
            eligible: true,
            issue: false,
        }
    }

    #[test]
    fn one_dispatch_preserves_deadlines_and_retires_exhausted_slots() {
        let plan = pull_window(&[sent(10, 2), sent(2, 1), sent(9, 3), sent(10, 3)], 10).unwrap();
        assert_eq!(plan.actions, [Retry, Wait, Wait, Cancel]);
        assert_eq!(plan.wake_us, Some(1));
        assert_eq!(pull_window(&[], 10).unwrap().wake_us, None);
    }

    #[test]
    fn committed_cursor_does_not_inherit_the_previous_timeout_or_permission() {
        let next = PullSlot {
            issue: true,
            ..sent(2, 1)
        };
        let stale = PullSlot {
            eligible: false,
            ..next
        };
        let plan = pull_window(&[next, stale, sent(u64::MAX, 1)], 10).unwrap();
        assert_eq!(plan.actions, [Issue, Cancel, Retry, Wait]);
        assert_eq!(plan.wake_us, None);
        assert!(pull_window(&[PullSlot { attempt: 2, ..next }], 10).is_none());
    }

    #[test]
    fn invalid_window_has_no_partial_effects() {
        for attempt in [0, ATTEMPTS + 1] {
            assert!(pull_window(&[sent(10, 2), sent(9, attempt)], 10).is_none());
        }
        assert!(pull_window(&[sent(0, 1); ACTIVE + 1], 10).is_none());
        assert!(pull_window(&[], 0).is_none());
        assert!(pull_window(&[], MAX_PULL_TIMEOUT_US + 1).is_none());
    }
}

/// Positions count local contact and group records, including rows filtered
/// out by the caller. Only eligible chats consume the wire allowance. The
/// next position is the first record the caller did not examine.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DigestWindow {
    pub start: u32,
    pub slots: usize,
    pub saved: bool,
}

/// Repeated status events within a cache lifetime must not walk through a
/// whole address book. A restored cursor has no live cache. When the list
/// shrinks under either cursor, start over without skipping the first row.
pub fn digest_window(
    rows: u32,
    current: u32,
    resume: u32,
    age_ms: Option<u64>,
    messages: bool,
    saved: bool,
) -> DigestWindow {
    let candidate = match age_ms {
        Some(0..20_000) => current,
        _ => resume,
    };
    let start = if messages && candidate < rows {
        candidate
    } else {
        0
    };
    let slots = if messages {
        CHATS - usize::from(saved)
    } else {
        0
    };
    DigestWindow {
        start,
        slots,
        saved,
    }
}

#[cfg(test)]
mod digest_tests {
    use super::*;

    #[test]
    fn short_bursts_share_a_window_but_restart_uses_the_next_position() {
        let window = |age| digest_window(1_000, 255, 510, age, true, true);
        assert_eq!(window(Some(0)).start, 255);
        assert_eq!(window(Some(19_999)).start, 255);
        assert_eq!(window(Some(20_000)).start, 510);
        assert_eq!(window(None).start, 510);
        assert_eq!(window(None).slots, 255);
        assert!(window(None).saved);
        for rows in [0, 1, 254, 255] {
            for age in [None, Some(0)] {
                assert_eq!(digest_window(rows, 255, 510, age, true, false).start, 0);
            }
        }
    }

    #[test]
    fn opt_out_never_grants_a_slot_and_saved_is_independent() {
        for saved in [true, false] {
            let off = digest_window(1000, 0, 250, None, false, saved);
            assert_eq!(
                off,
                DigestWindow {
                    start: 0,
                    slots: 0,
                    saved
                }
            );
            let on = digest_window(1000, 0, 250, None, true, saved);
            assert_eq!(on.slots + usize::from(on.saved), CHATS);
            assert_eq!(on.start, 250);
        }
    }
}

/// A retry with a newly authenticated request id can replace the prior
/// timer for that chat. A duplicate cannot keep extending the deadline.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Wait {
    Start(u32),
    Replace(u32),
}

pub fn defer(
    seconds: i64,
    capacity: bool,
    occupied: bool,
    tagged: bool,
    scheduled: bool,
) -> Option<Wait> {
    let delay = seconds.clamp(10, 3600) as u32;
    if tagged && scheduled {
        None
    } else if occupied {
        tagged.then_some(Wait::Replace(delay))
    } else {
        capacity.then_some(Wait::Start(delay))
    }
}

/// A deferred permission is local and short lived. Check the original
/// wall clock and monotonic deadline again when the scheduler wakes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct LatePage {
    pub rows: u64,
    pub page_limit: u64,
    pub taken: u64,
    pub terminal: bool,
    pub saved: bool,
}

pub fn late_admission(age_us: i64, elapsed_us: i64, ttl_us: i64, page: Option<LatePage>) -> bool {
    if !(0..ttl_us).contains(&age_us) || !(0..ttl_us).contains(&elapsed_us) {
        return false;
    }
    let Some(page) = page else {
        return true;
    };
    let limit = if page.saved { SAVED_ROWS } else { DIRECT_ROWS } as u64;
    page.terminal
        && page.rows > 0
        && page.rows <= page.page_limit.min(PAGE_ROWS as u64)
        && page.rows <= limit.saturating_sub(page.taken)
}

#[cfg(test)]
mod deferred_tests {
    use super::*;

    #[test]
    fn only_a_new_tag_replaces_an_existing_wait_without_using_capacity() {
        assert_eq!(defer(1, true, false, false, false), Some(Wait::Start(10)));
        assert_eq!(
            defer(4000, false, true, true, false),
            Some(Wait::Replace(3600))
        );
        assert_eq!(defer(90, true, true, false, false), None);
        assert_eq!(defer(90, true, true, true, true), None);
        assert_eq!(defer(90, true, false, true, true), None);
        assert_eq!(defer(90, false, false, true, false), None);
    }

    #[test]
    fn a_late_reply_is_one_terminal_page_within_both_clocks_and_budgets() {
        let page = LatePage {
            rows: 50,
            page_limit: 50,
            taken: 450,
            terminal: true,
            saved: false,
        };
        assert!(late_admission(0, 0, 10, None));
        assert!(late_admission(9, 9, 10, Some(page)));
        for (wall, elapsed) in [(-1, 0), (0, -1), (10, 0), (0, 10)] {
            assert!(!late_admission(wall, elapsed, 10, None));
            assert!(!late_admission(wall, elapsed, 10, Some(page)));
        }
        let accepts = |p| late_admission(0, 0, 1, Some(p));
        assert!(!accepts(LatePage {
            terminal: false,
            ..page
        }));
        assert!(!accepts(LatePage { rows: 0, ..page }));
        assert!(!accepts(LatePage {
            page_limit: 49,
            ..page
        }));
        assert!(!accepts(LatePage { taken: 451, ..page }));
        assert!(!accepts(LatePage {
            taken: u64::MAX,
            ..page
        }));
        assert!(accepts(LatePage {
            saved: true,
            taken: 4950,
            ..page
        }));
        assert!(!accepts(LatePage {
            saved: true,
            taken: 4951,
            ..page
        }));
    }
}

/// A negotiated continuation has a specific cursor and needs an active
/// request to authorize the next page. Keep its slot through a long wait,
/// charging the retry on wake. Leave one slot for chats still in the FIFO.
pub fn cursor_retry(
    attempt: u32,
    held: usize,
    taken: u64,
    saved: bool,
    dirty: bool,
) -> Option<u32> {
    let budget = if saved { SAVED_ROWS } else { DIRECT_ROWS };
    if dirty || !(1..ATTEMPTS).contains(&attempt) || held >= ACTIVE - 1 || taken >= budget as u64 {
        return None;
    }
    Some(attempt + 1)
}

#[cfg(test)]
mod cursor_tests {
    use super::*;
    #[test]
    fn cursor_waits_share_the_retry_and_row_limits_and_leave_a_slot_free() {
        assert_eq!(cursor_retry(1, 0, 0, false, false), Some(2));
        assert_eq!(cursor_retry(2, 2, 499, false, false), Some(3));
        assert_eq!(cursor_retry(2, 3, 0, false, false), None);
        assert_eq!(cursor_retry(3, 0, 0, true, false), None);
        assert_eq!(cursor_retry(0, 0, 0, true, false), None);
        assert_eq!(cursor_retry(1, 0, 0, true, true), None);
        assert_eq!(cursor_retry(2, 0, 500, false, false), None);
        assert_eq!(cursor_retry(2, 0, 4999, true, false), Some(3));
        assert_eq!(cursor_retry(2, 0, 5000, true, false), None);
    }
}

/// A journaled turn may represent a sent request or the next cursor
/// committed atomically with a saved page. An unissued cursor cannot
/// carry a reply id. Its first request must be created after restart.
#[derive(Clone, Copy, Debug)]
pub struct JournalTurn {
    pub generation: u64,
    pub attempt: u32,
    pub taken: u64,
    pub sent_us: u64,
    pub saved: bool,
    pub issue: bool,
    pub cursor: bool,
    pub tagged: bool,
}

impl JournalTurn {
    pub fn restore(
        self,
        checkpoint_us: u64,
        now_us: u64,
        current: bool,
        negotiated: bool,
        allowed: bool,
    ) -> Action {
        let cap = if self.saved { SAVED_ROWS } else { DIRECT_ROWS };
        if self.generation > (1 << 53) - 1
            || self.taken >= cap as u64
            || self.sent_us > checkpoint_us
            || checkpoint_us > now_us
            || (self.issue && (self.attempt != 1 || !self.cursor || self.tagged))
            || (self.tagged && !negotiated)
        {
            return Action::Cancel;
        }
        let request = Request {
            generation: self.generation,
            attempt: self.attempt,
            pending: 0,
        };
        request.recover(((now_us - self.sent_us) / 1000) as i64, current, allowed)
    }
}

#[cfg(test)]
mod journal_tests {
    use super::*;
    const TURN: JournalTurn = JournalTurn {
        generation: 1,
        attempt: 1,
        taken: 499,
        sent_us: 1,
        saved: false,
        issue: false,
        cursor: true,
        tagged: true,
    };
    #[test]
    fn sent_and_committed_are_mutually_exclusive_states() {
        let check = |row: JournalTurn| row.restore(2, 3, true, true, true);
        assert_eq!(check(TURN), Action::Retry);
        assert_eq!(TURN.restore(2, 3, true, true, false), Action::Ignore);
        assert_eq!(TURN.restore(2, 3, true, false, true), Action::Cancel);
        assert_eq!(TURN.restore(2, 3, false, true, true), Action::Cancel);
        assert_eq!(
            check(JournalTurn {
                issue: true,
                ..TURN
            }),
            Action::Cancel
        );
        let prepared = JournalTurn {
            issue: true,
            tagged: false,
            ..TURN
        };
        assert_eq!(check(prepared), Action::Retry);
        assert_eq!(
            check(JournalTurn {
                cursor: false,
                ..prepared
            }),
            Action::Cancel
        );
        assert_eq!(
            check(JournalTurn {
                attempt: 2,
                ..prepared
            }),
            Action::Cancel
        );
    }
    #[test]
    fn checkpoint_bounds_apply_to_each_turn() {
        let check = |row: JournalTurn| row.restore(2, 3, true, true, true);
        assert_eq!(
            TURN.restore(2, 86_400_000_000, true, true, true),
            Action::Retry
        );
        assert_eq!(
            TURN.restore(2, 86_400_000_001, true, true, true),
            Action::Cancel
        );
        assert_eq!(TURN.restore(0, 3, true, true, true), Action::Cancel);
        assert_eq!(TURN.restore(3, 2, true, true, true), Action::Cancel);
        assert_eq!(
            check(JournalTurn {
                generation: 1 << 53,
                ..TURN
            }),
            Action::Cancel
        );
        assert_eq!(check(JournalTurn { taken: 500, ..TURN }), Action::Cancel);
        assert_eq!(
            check(JournalTurn {
                saved: true,
                taken: 500,
                ..TURN
            }),
            Action::Retry
        );
        assert_eq!(
            check(JournalTurn {
                saved: true,
                taken: 5000,
                ..TURN
            }),
            Action::Cancel
        );
    }
}

/// Validate an entire negotiated frame before importing its first row.
/// Empty pages may advance past rows skipped by the sender. The character
/// budget is UTF-16, independent of the encrypted envelope's byte debit.
pub fn admit_tagged(
    rows: u64,
    characters: u64,
    limit: u64,
    more: bool,
    cursor: Option<bool>,
) -> bool {
    (1..=PAGE_ROWS as u64).contains(&limit)
        && rows <= limit
        && (rows == 0) == (characters == 0)
        && rows <= characters
        && characters <= PAGE_CHARS
        && cursor.unwrap_or(!more)
}

/// A cursor-only continuation can represent a skipped oversized row.
/// Charge at least one unit of the per-chat continuation budget for each
/// advance, even when the producer had no encodable payload.
pub fn progress(taken: u64, rows: u64, saved: bool, advances: bool) -> u64 {
    let cap = if saved { SAVED_ROWS } else { DIRECT_ROWS } as u64;
    taken.saturating_add(rows.max(u64::from(advances))).min(cap)
}

#[test]
fn empty_advances_are_bounded_and_terminal_empty_pages_are_free() {
    for (saved, cap) in [(true, SAVED_ROWS as u64), (false, DIRECT_ROWS as u64)] {
        let mut taken = 0;
        for cost in 1..=cap {
            taken = progress(taken, 0, saved, true);
            assert_eq!(taken, cost);
        }
        assert_eq!(progress(42, 0, saved, false), 42);
        assert_eq!(progress(42, 50, saved, true), 92);
        assert_eq!(progress(cap - 1, 50, saved, true), cap);
        assert_eq!(progress(u64::MAX, u64::MAX, saved, true), cap);
    }
}

#[test]
fn negotiated_frames_respect_the_producer_budget_before_import() {
    let n = PAGE_ROWS as u64;
    assert!(admit_tagged(0, 0, n, false, None));
    assert!(admit_tagged(0, 0, n, true, Some(true)));
    assert!(admit_tagged(1, PAGE_CHARS, n, false, Some(true)));
    assert!(admit_tagged(n, PAGE_CHARS, n, true, Some(true)));
    assert!(!admit_tagged(n, PAGE_CHARS + 1, n, false, None));
    assert!(!admit_tagged(n + 1, n + 1, n, false, None));
    assert!(!admit_tagged(2, 2, 1, false, None));
    assert!(!admit_tagged(1, 0, n, false, None));
    assert!(!admit_tagged(0, 1, n, false, None));
    assert!(!admit_tagged(1, 1, n, true, None));
    assert!(!admit_tagged(1, 1, n, false, Some(false)));
    assert!(!admit_tagged(1, u64::MAX, n, false, None));
    assert!(!admit_tagged(1, 1, u64::MAX, false, None));
}

/// A request or refusal belongs to its exact authenticated turn. Only a
/// digest may be reissued with fewer subjects and a fresh envelope id.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Metadata {
    pub messages: bool,
    pub saved: bool,
    pub complete: bool,
}

impl Metadata {
    pub fn plan(
        chats: u16,
        saved: u16,
        eligible: u16,
        messages: bool,
        notes: bool,
        digest: bool,
    ) -> Option<Self> {
        let count = usize::from(chats) + usize::from(saved);
        let limit = if digest { CHATS } else { 32 };
        if count == 0 || count > limit || eligible > chats {
            return None;
        }
        let complete = (chats == 0 || (messages && eligible == chats)) && (saved == 0 || notes);
        let send = complete || digest;
        Some(Self {
            messages: send && eligible != 0 && messages,
            saved: send && saved != 0 && notes,
            complete,
        })
    }
}

#[test]
fn partial_metadata_does_not_authorize_an_indivisible_request() {
    let run = |eligible, digest| Metadata::plan(2, 1, eligible, true, false, digest);
    assert_eq!(
        run(1, true),
        Some(Metadata {
            messages: true,
            saved: false,
            complete: false
        })
    );
    assert_eq!(
        run(2, false),
        Some(Metadata {
            messages: false,
            saved: false,
            complete: false
        })
    );
    assert_eq!(run(3, true), None);
    assert_eq!(Metadata::plan(0, 0, 0, true, true, true), None);
    assert_eq!(Metadata::plan(u16::MAX, 1, 1, true, true, true), None);
    assert_eq!(Metadata::plan(32, 1, 32, true, true, false), None);
    assert!(
        Metadata::plan(255, 1, 255, true, true, true)
            .unwrap()
            .complete
    );
}

/// Outbound history retains the deployed UTF-16 limit. The independent
/// byte reservation covers an escaped JSON array and its current cursor.
pub const PAGE_CHARS: u64 = 48 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RowAction {
    Stop,
    Skip,
    Include(u64),
}

#[derive(Clone, Copy, Debug)]
pub struct PageBudget {
    pub chars: u64,
    pub payload: u64,
    pub reserved: Option<u64>,
}

impl PageBudget {
    /// A legacy oversized row can advance the cursor without a payload.
    /// If this is a delayed rebuild, never skip a row that was sendable
    /// on the original pass. A changed cursor must still fit its grant.
    pub fn consider(self, chars: u64, quoted: u64, header: u64, skipped: bool) -> RowAction {
        use RowAction::{Include, Skip, Stop};
        if chars == 0 || self.chars > PAGE_CHARS {
            return Stop;
        }
        let charge = if chars > PAGE_CHARS {
            if self.reserved.is_some() && !skipped {
                return Stop;
            }
            0
        } else {
            if chars > PAGE_CHARS - self.chars || quoted < 2 {
                return Stop;
            }
            let Some(bytes) = quoted.checked_add(u64::from(self.payload != 0)) else {
                return Stop;
            };
            bytes
        };
        let Some(next) = self.payload.checked_add(charge) else {
            return Stop;
        };
        if let Some(limit) = self.reserved
            && (header == 0 || header > limit || next > limit - header)
        {
            return Stop;
        }
        if charge == 0 { Skip } else { Include(charge) }
    }
}

#[test]
fn outbound_rows_obey_both_caps_including_separator_and_cursor() {
    use RowAction::{Include, Skip, Stop};
    let frame = PageBudget {
        chars: PAGE_CHARS - 3,
        payload: 60_000,
        reserved: Some(60_108),
    };
    assert_eq!(frame.consider(3, 7, 100, false), Include(8));
    assert_eq!(frame.consider(4, 7, 100, false), Stop);
    assert_eq!(frame.consider(3, 8, 100, false), Stop);
    assert_eq!(frame.consider(3, 7, 101, false), Stop);
    assert_eq!(frame.consider(PAGE_CHARS + 1, 0, 100, false), Stop);
    assert_eq!(frame.consider(PAGE_CHARS + 1, 0, 108, true), Skip);
    assert_eq!(frame.consider(PAGE_CHARS + 1, 0, 109, true), Stop);
    assert_eq!(frame.consider(3, 7, 100, true), Include(8));
    assert_eq!(frame.consider(3, u64::MAX, 100, true), Stop);
    let first = PageBudget {
        chars: 0,
        payload: 0,
        reserved: None,
    };
    assert_eq!(
        first.consider(PAGE_CHARS, 70_000, 0, false),
        Include(70_000)
    );
    assert_eq!(first.consider(PAGE_CHARS + 1, 0, 0, false), Skip);
}

/// A fresh catalog supplies current subjects. Recovery needs the same
/// identity as the original catalog. Older journals carry names only, so
/// only Saved is unambiguous under the already verified sibling scope.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum BacklogOrigin {
    Catalog,
    Checkpoint,
    Legacy,
}

impl Queue {
    /// One bit per offered position, in FIFO order. Reject malformed
    /// queue state before granting even a single new position.
    pub fn select(
        self,
        origin: BacklogOrigin,
        eligible: u32,
        occupied: u32,
        matching: u32,
        saved: u32,
    ) -> Option<u32> {
        if self.active > ACTIVE || self.waiting > CHATS - self.active {
            return None;
        }
        let proof = match origin {
            BacklogOrigin::Catalog => u32::MAX,
            BacklogOrigin::Checkpoint => matching,
            BacklogOrigin::Legacy => saved,
        };
        let mut positions = eligible & proof & !occupied;
        let mut selected = 0;
        for _ in 0..self.admit(positions.count_ones() as usize) {
            selected |= positions & positions.wrapping_neg();
            positions &= positions - 1;
        }
        Some(selected)
    }
}

#[test]
fn waiting_names_cannot_rebind_or_exhaust_slots_by_repetition() {
    use BacklogOrigin::*;
    let queue = Queue {
        active: 4,
        waiting: 250,
    };
    assert_eq!(queue.select(Catalog, 15, 2, 0, 0), Some(5));
    assert_eq!(queue.select(Checkpoint, 15, 2, 14, 0), Some(12));
    assert_eq!(queue.select(Legacy, 15, 2, 14, 8), Some(8));
    assert_eq!(queue.select(Legacy, 15, 8, 15, 8), Some(0));
    assert_eq!(queue.select(Checkpoint, 15, 0, 0, 8), Some(0));
    let full = Queue {
        waiting: 252,
        ..queue
    };
    assert_eq!(full.select(Catalog, !0, 0, 0, 0), Some(0));
    assert_eq!(Queue::default().select(Catalog, !0, 0, 0, 0), Some(!0));
    assert_eq!(queue.select(Checkpoint, !0, 0, 1 << 31, 0), Some(1 << 31));
    for malformed in [
        Queue { active: 5, ..queue },
        Queue {
            waiting: 253,
            ..queue
        },
    ] {
        assert_eq!(malformed.select(Catalog, 1, 0, 0, 0), None);
    }
}
