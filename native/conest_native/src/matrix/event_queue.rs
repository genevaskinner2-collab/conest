//! A single FIFO for the FFI reader. Command replies have independent
//! admission and byte capacity, so a busy sync cannot consume their slots.
//! The caller serializes generation changes and admissions under OWNER.
use std::{
    collections::VecDeque,
    sync::{Arc, Condvar, Mutex, MutexGuard},
    time::Duration,
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, broadcast, oneshot, watch};

// Keep two of the existing update slots for the SDK session watcher.
// One indivisible refresh may exceed its charge. Even then the watcher
// must be able to publish a subsequent revocation without a reader.
const SESSION_BYTES: u32 = 64 << 10;
const REVOCATION_BYTES: u32 = 1 << 10;

pub(super) enum SessionNotice<T> {
    Refresh(T),
    Revoked,
}

async fn login_published(login: &mut Option<oneshot::Receiver<()>>) -> bool {
    match login.take() {
        Some(queued) => queued.await.is_ok(),
        None => true,
    }
}

/// Keep one receive active while publishing a token snapshot. A repeated
/// refresh can claim an ordinary slot and still block on timeline bytes.
/// A newer valid snapshot or revocation then supersedes only that pending
/// send. Dropping its future releases the slot and any partial byte claim.
/// Published frames, command replies and revocations are never replaced.
pub(super) async fn watch_session<C: Clone, T, F: Future<Output = ()>>(
    mut changes: broadcast::Receiver<C>,
    login: oneshot::Receiver<()>,
    mut snapshot: impl FnMut(C) -> Option<SessionNotice<T>>,
    mut publish: impl FnMut(SessionNotice<T>) -> F,
) {
    use broadcast::error::RecvError;

    let mut login = Some(login);
    let mut refresh: Option<std::pin::Pin<Box<F>>> = None;
    let mut skipped = false;
    loop {
        let received = if let Some(queued) = login.as_mut() {
            // The SDK starts work during login. Keep reading its single-slot
            // channel, but Dart cannot attribute a notice before the result.
            tokio::select! {
                biased;
                result = queued => {
                    if result.is_err() { return; }
                    login = None;
                    continue;
                }
                change = changes.recv() => change,
            }
        } else if let Some(send) = refresh.as_mut() {
            tokio::select! {
                biased;
                () = send => {
                    refresh = None;
                    continue;
                }
                change = changes.recv() => change,
            }
        } else {
            changes.recv().await
        };
        let notice = match received {
            Ok(change) => snapshot(change),
            Err(RecvError::Lagged(_)) => None,
            Err(RecvError::Closed) => {
                if let Some(send) = refresh
                    && login_published(&mut login).await
                {
                    send.await;
                }
                return;
            }
        };
        let Some(notice) = notice else {
            // After lag the next receive can read the retained change.
            // Yield if a continuous burst keeps overtaking the receiver.
            if skipped {
                tokio::task::yield_now().await;
            }
            skipped = true;
            continue;
        };
        skipped = false;
        match notice {
            SessionNotice::Refresh(_) => refresh = Some(Box::pin(publish(notice))),
            SessionNotice::Revoked => {
                drop(refresh.take());
                if !login_published(&mut login).await {
                    return;
                }
                publish(notice).await;
            }
        }
    }
}

#[derive(Clone)]
struct Budget {
    slots: Arc<Semaphore>,
    bytes: Arc<Semaphore>,
    limit: u32,
}

impl Budget {
    fn new(count: usize, limit: u32) -> Self {
        Self {
            slots: Arc::new(Semaphore::new(count)),
            bytes: Arc::new(Semaphore::new(limit as usize)),
            limit,
        }
    }

    fn renew(&mut self, count: usize) {
        self.slots.close();
        self.bytes.close();
        *self = Self::new(count, self.limit);
    }

    async fn reserve(self) -> Option<Ticket> {
        Some(Ticket {
            slot: self.slots.acquire_owned().await.ok()?,
            bytes: self.bytes,
            limit: self.limit,
            session: None,
        })
    }
}

pub(super) struct Ticket {
    slot: OwnedSemaphorePermit,
    bytes: Arc<Semaphore>,
    limit: u32,
    session: Option<watch::Receiver<()>>,
}

struct Frame {
    wire: String,
    // Both permits remain charged until the reader removes this frame.
    // The single synchronous retirement acknowledgement has its own slot.
    permits: Option<(OwnedSemaphorePermit, OwnedSemaphorePermit)>,
}

struct State {
    fifo: VecDeque<Frame>,
    updates: Budget,
    refresh: Budget,
    revocation: Budget,
    replies: Budget,
    session_ended: watch::Sender<()>,
}

impl State {
    fn retire_notifications(&mut self, updates: usize) {
        self.updates.renew(updates);
        self.refresh.renew(1);
        self.revocation.renew(1);
    }
}

pub(super) struct EventQueue {
    state: Mutex<State>,
    ready: Condvar,
    updates: usize,
    replies: usize,
}

impl EventQueue {
    pub(super) fn new() -> Self {
        // Match the Dart command bound. Leave one slot for retirement.
        Self::bounded(4096 - 256 - 1 - 2, (12 << 20) - SESSION_BYTES, 256, 4 << 20)
    }

    pub(super) fn bounded(
        updates: usize,
        update_bytes: u32,
        replies: usize,
        reply_bytes: u32,
    ) -> Self {
        Self {
            state: Mutex::new(State {
                fifo: VecDeque::new(),
                updates: Budget::new(updates, update_bytes),
                refresh: Budget::new(1, SESSION_BYTES - REVOCATION_BYTES),
                revocation: Budget::new(1, REVOCATION_BYTES),
                replies: Budget::new(replies, reply_bytes),
                session_ended: watch::channel(()).0,
            }),
            ready: Condvar::new(),
            updates,
            replies,
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Synchronous command admission, before launching any SDK work.
    pub(super) fn reserve_reply(&self) -> Option<Ticket> {
        let state = self.lock();
        let budget = &state.replies;
        Some(Ticket {
            slot: budget.slots.clone().try_acquire_owned().ok()?,
            bytes: budget.bytes.clone(),
            limit: budget.limit,
            session: Some(state.session_ended.subscribe()),
        })
    }

    /// Capture the current budget under OWNER, then await it without locks.
    pub(super) fn reserve_notification(
        &self,
        kind: Option<&str>,
    ) -> impl Future<Output = Option<Ticket>> + Send + 'static {
        let (updates, reserved) = {
            let state = self.lock();
            let reserved = match kind {
                Some("session") => Some(state.refresh.clone()),
                Some("session_revoked") => Some(state.revocation.clone()),
                _ => None,
            };
            (state.updates.clone(), reserved)
        };
        async move {
            let Some(reserved) = reserved else {
                return updates.reserve().await;
            };
            // Repeated changes can still use ordinary capacity. Do not
            // block the SDK's single-entry broadcast on a busy timeline
            // when the reservation for this kind is available.
            tokio::select! {
                biased;
                ticket = reserved.reserve() => ticket,
                ticket = updates.reserve() => ticket,
            }
        }
    }

    #[cfg(test)]
    pub(super) fn reserve_update(&self) -> impl Future<Output = Option<Ticket>> + Send + 'static {
        self.reserve_notification(None)
    }

    pub(super) async fn push(&self, ticket: Ticket, wire: String) {
        self.enqueue(ticket, wire, None::<fn() -> String>).await;
    }

    /// Sign-out keeps the client tag but replaces the session. A result
    /// that waited for space must still belong to the same session at
    /// publication. Charge a replacement error against its own size.
    /// Only the original, successfully queued frame releases a login.
    pub(super) async fn reply(
        &self,
        ticket: Ticket,
        wire: String,
        retired: impl FnOnce() -> String,
    ) -> bool {
        self.enqueue(ticket, wire, Some(retired)).await
    }

    async fn enqueue(
        &self,
        mut ticket: Ticket,
        mut wire: String,
        mut retired: Option<impl FnOnce() -> String>,
    ) -> bool {
        loop {
            // An indivisible legacy result larger than its byte budget must
            // travel alone. Never drop or truncate a successful response.
            let charge = wire.capacity().clamp(1, ticket.limit as usize) as u32;
            let waiting = ticket.bytes.clone().acquire_many_owned(charge);
            // A fair semaphore can already have reserved the remaining
            // bytes for a large result. On sign-out release that claim
            // immediately so a small retirement error and logout can fit.
            let acquired = if let Some(session) = ticket.session.as_mut()
                && let Some(expired) = retired.take()
            {
                tokio::select! {
                    biased;
                    _ = session.changed() => {
                        wire = expired();
                        continue;
                    }
                    bytes = waiting => {
                        retired = Some(expired);
                        bytes
                    }
                }
            } else {
                waiting.await
            };
            let Ok(bytes) = acquired else {
                return false;
            };
            let mut state = self.lock();
            // Retirement can also race the last permit acquisition.
            if ticket.slot.semaphore().is_closed() {
                return false;
            }
            if ticket
                .session
                .as_ref()
                .is_some_and(|session| session.has_changed().unwrap_or(true))
                && let Some(expired) = retired.take()
            {
                drop(state);
                drop(bytes);
                wire = expired();
                continue;
            }
            state.fifo.push_back(Frame {
                wire,
                permits: Some((ticket.slot, bytes)),
            });
            self.ready.notify_one();
            return retired.is_some();
        }
    }

    pub(super) fn pop(&self, timeout: Duration) -> Option<String> {
        let (mut state, _) = self
            .ready
            .wait_timeout_while(self.lock(), timeout, |state| state.fifo.is_empty())
            .unwrap_or_else(|e| e.into_inner());
        state.fifo.pop_front().map(|frame| frame.wire)
    }

    /// A sign-out retires notifications. Already accepted commands on
    /// that client still get a result, including the sign-out itself.
    pub(super) fn end_session(&self) {
        let mut state = self.lock();
        state.session_ended.send_replace(());
        state.retire_notifications(self.updates);
        state.fifo.retain(|frame| {
            frame
                .permits
                .as_ref()
                .is_none_or(|(slot, _)| !slot.semaphore().is_closed())
        });
    }

    /// On client replacement the old caller has retired its requests.
    /// Close all budgets to wake blocked producers without a reader.
    pub(super) fn replace_client(&self, acknowledgement: Option<String>) {
        let mut state = self.lock();
        state.retire_notifications(self.updates);
        state.replies.renew(self.replies);
        state.fifo.clear();
        if let Some(wire) = acknowledgement {
            state.fifo.push_back(Frame {
                wire,
                permits: None,
            });
            self.ready.notify_one();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        pin::pin,
        task::{Context, Poll, Waker},
    };

    fn pending<F: Future>(future: std::pin::Pin<&mut F>) {
        assert!(matches!(
            future.poll(&mut Context::from_waker(Waker::noop())),
            Poll::Pending
        ));
    }

    fn ready<F: Future>(future: F) -> F::Output {
        let Poll::Ready(result) = pin!(future).poll(&mut Context::from_waker(Waker::noop())) else {
            panic!("unexpected backpressure");
        };
        result
    }

    async fn update(queue: &EventQueue, text: &str) {
        queue
            .push(queue.reserve_update().await.unwrap(), text.to_owned())
            .await;
    }

    async fn notify(queue: &EventQueue, kind: &str, wire: &str) {
        let ticket = queue.reserve_notification(Some(kind)).await.unwrap();
        queue.push(ticket, wire.to_owned()).await;
    }

    fn watcher<'a>(
        queue: &'a EventQueue,
        changes: broadcast::Receiver<&'static str>,
    ) -> impl Future<Output = ()> + 'a {
        let (ready, queued) = oneshot::channel();
        ready.send(()).unwrap();
        starting_watcher(queue, changes, queued)
    }

    fn starting_watcher<'a>(
        queue: &'a EventQueue,
        changes: broadcast::Receiver<&'static str>,
        queued: oneshot::Receiver<()>,
    ) -> impl Future<Output = ()> + 'a {
        watch_session(
            changes,
            queued,
            |change| match change {
                "revoked" => Some(SessionNotice::Revoked),
                "invalid" => None,
                token => Some(SessionNotice::Refresh(token)),
            },
            move |notice| match notice {
                SessionNotice::Refresh(token) => notify(queue, "session", token),
                SessionNotice::Revoked => notify(queue, "session_revoked", "revoked"),
            },
        )
    }

    #[tokio::test]
    async fn early_sdk_changes_follow_the_login_result_under_reply_pressure() {
        for latest in ["revoked", "renewed"] {
            let queue = EventQueue::bounded(1, 8, 2, 8);
            ready(queue.push(queue.reserve_reply().unwrap(), "occupied".into()));
            let (release, queued) = oneshot::channel();
            let (tx, rx) = broadcast::channel(1);
            // Initialization can announce a token before install runs.
            tx.send("initial").unwrap();
            let mut watch = pin!(starting_watcher(&queue, rx, queued));
            pending(watch.as_mut());
            let mut login = pin!(queue.reply(
                queue.reserve_reply().unwrap(),
                "login".into(),
                || panic!("active login")
            ));
            pending(login.as_mut());
            tx.send("overtaken").unwrap();
            tx.send(latest).unwrap();
            drop(tx);
            pending(watch.as_mut());
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("occupied"));
            assert!(queue.pop(Duration::ZERO).is_none());
            assert!(ready(login.as_mut()));
            release.send(()).unwrap();
            ready(watch.as_mut());
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("login"));
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some(latest));
            assert!(queue.pop(Duration::ZERO).is_none());
        }
    }

    #[tokio::test]
    async fn aborted_login_closes_idle_and_pending_watchers_without_a_reader() {
        for notice in [None, Some("revoked"), Some("renewed")] {
            let queue = EventQueue::bounded(1, 8, 1, 8);
            let (release, queued) = oneshot::channel();
            let (tx, rx) = broadcast::channel(1);
            let mut watch = pin!(starting_watcher(&queue, rx, queued));
            if let Some(change) = notice {
                tx.send(change).unwrap();
            }
            pending(watch.as_mut());
            drop(release);
            ready(watch.as_mut());
            assert_eq!(tx.receiver_count(), 0);
            assert!(queue.pop(Duration::ZERO).is_none());
        }
    }

    #[tokio::test]
    async fn login_replaced_during_publication_does_not_release_early_notices() {
        for replace in [false, true] {
            let queue = EventQueue::bounded(1, 8, 2, 8);
            ready(queue.push(queue.reserve_reply().unwrap(), "occupied".into()));
            let (release, queued) = oneshot::channel();
            let (tx, rx) = broadcast::channel(1);
            let mut watch = pin!(starting_watcher(&queue, rx, queued));
            tx.send("revoked").unwrap();
            pending(watch.as_mut());
            let mut login = pin!(queue.reply(
                queue.reserve_reply().unwrap(),
                "login".into(),
                || "retired".into()
            ));
            pending(login.as_mut());
            if replace {
                queue.replace_client(None);
            } else {
                queue.end_session();
                assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("occupied"));
            }
            assert!(!ready(login.as_mut()));
            drop(release);
            ready(notify(&queue, "session", "next"));
            ready(watch.as_mut());
            if !replace {
                assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("retired"));
            }
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("next"));
            assert!(queue.pop(Duration::ZERO).is_none());
        }
    }

    #[tokio::test]
    async fn lagged_watcher_reaches_revocation_behind_a_blocked_second_refresh() {
        for slots in [1, 2] {
            let queue = EventQueue::bounded(slots, 12, 1, 8);
            ready(notify(&queue, "timeline", "timeline"));
            // Match the SDK's single retained SessionChange.
            let (tx, rx) = broadcast::channel(1);
            let mut watch = pin!(watcher(&queue, rx));
            tx.send("published").unwrap();
            pending(watch.as_mut());
            tx.send("superseded").unwrap();
            pending(watch.as_mut());
            // The refresh is blocked on a slot or the last six bytes.
            assert_eq!(queue.lock().updates.slots.available_permits(), 0);
            let reply = queue.reserve_reply().unwrap();
            ready(queue.reply(reply, "done".into(), || panic!("live command")));
            tx.send("missed").unwrap();
            tx.send("revoked").unwrap();
            drop(tx);
            ready(watch.as_mut());
            assert_eq!(queue.lock().updates.bytes.available_permits(), 4);
            assert_eq!(queue.lock().updates.slots.available_permits(), slots - 1);
            for expected in ["timeline", "published", "done", "revoked"] {
                assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some(expected));
            }
            assert!(queue.pop(Duration::ZERO).is_none());
        }
    }

    #[tokio::test]
    async fn channel_close_drains_only_the_latest_valid_unpublished_refresh() {
        for (next, expected) in [
            (None, "older"),
            (Some("invalid"), "older"),
            (Some("new"), "new"),
        ] {
            let queue = EventQueue::bounded(2, 8, 1, 8);
            ready(notify(&queue, "timeline", "timeline"));
            ready(notify(&queue, "session", "first"));
            let (tx, rx) = broadcast::channel(1);
            let mut watch = pin!(watcher(&queue, rx));
            tx.send("older").unwrap();
            pending(watch.as_mut());
            if let Some(value) = next {
                tx.send("missed").unwrap();
                tx.send(value).unwrap();
            }
            drop(tx);
            pending(watch.as_mut());
            // A lag followed by an invalid snapshot yields once before
            // observing close. Neither is authority to discard "older".
            pending(watch.as_mut());
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("timeline"));
            ready(watch.as_mut());
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("first"));
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some(expected));
            assert!(queue.pop(Duration::ZERO).is_none());
        }
    }

    #[tokio::test]
    async fn a_pending_revocation_cannot_be_replaced_by_a_refresh() {
        let queue = EventQueue::bounded(2, 8, 1, 8);
        ready(notify(&queue, "timeline", "timeline"));
        ready(notify(&queue, "session_revoked", "earlier"));
        let (tx, rx) = broadcast::channel(1);
        let mut watch = pin!(watcher(&queue, rx));
        tx.send("revoked").unwrap();
        pending(watch.as_mut());
        tx.send("later").unwrap();
        drop(tx);
        pending(watch.as_mut());
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("timeline"));
        ready(watch.as_mut());
        for expected in ["earlier", "revoked", "later"] {
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some(expected));
        }
        assert!(queue.pop(Duration::ZERO).is_none());
    }

    #[tokio::test]
    async fn retired_watcher_cannot_complete_a_stalled_send_in_the_next_session() {
        for replace in [false, true] {
            let queue = EventQueue::bounded(2, 8, 1, 8);
            ready(notify(&queue, "timeline", "timeline"));
            ready(notify(&queue, "session", "first"));
            let (tx, rx) = broadcast::channel(1);
            let mut watch = pin!(watcher(&queue, rx));
            tx.send("late").unwrap();
            pending(watch.as_mut());
            drop(tx);
            pending(watch.as_mut());
            if replace {
                queue.replace_client(None);
            } else {
                queue.end_session();
            }
            ready(notify(&queue, "session", "new"));
            ready(watch.as_mut());
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("new"));
            assert!(queue.pop(Duration::ZERO).is_none());
        }
    }

    #[test]
    fn session_slots_share_the_existing_notification_budget() {
        let queue = EventQueue::new();
        let state = queue.lock();
        let budgets = [&state.updates, &state.refresh, &state.revocation];
        let slots: usize = budgets.iter().map(|b| b.slots.available_permits()).sum();
        let bytes: usize = budgets.iter().map(|b| b.bytes.available_permits()).sum();
        assert_eq!(slots, 4096 - 256 - 1);
        assert_eq!(bytes, 12 << 20);
        assert_eq!(state.replies.slots.available_permits(), 256);
        assert_eq!(state.replies.bytes.available_permits(), 4 << 20);
    }

    #[tokio::test]
    async fn full_timeline_and_oversized_refresh_still_admit_revocation_and_reply() {
        for slots in [1, 2] {
            let queue = EventQueue::bounded(slots, 8, 1, 8);
            ready(notify(&queue, "timeline", "timeline"));
            // Block on the slot, then on bytes with a spare slot.
            let mut stalled = pin!(notify(&queue, "to_device", "later"));
            pending(stalled.as_mut());
            let refresh = "x".repeat(SESSION_BYTES as usize + 1);
            ready(notify(&queue, "session", &refresh));
            ready(notify(&queue, "session_revoked", "revoked"));
            let command = queue.reserve_reply().unwrap();
            ready(queue.reply(command, "accepted".into(), || panic!("live command")));
            assert!(queue.reserve_reply().is_none());
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("timeline"));
            ready(stalled.as_mut());
            for expected in [refresh.as_str(), "revoked", "accepted", "later"] {
                assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some(expected));
            }
            assert!(queue.pop(Duration::ZERO).is_none());
            assert!(queue.reserve_reply().is_some());
        }
    }

    #[tokio::test]
    async fn successive_refreshes_can_use_idle_update_capacity() {
        let queue = EventQueue::bounded(1, 8, 1, 8);
        ready(notify(&queue, "session", "first"));
        ready(notify(&queue, "session", "second"));
        ready(notify(&queue, "session_revoked", "revoked"));
        for expected in ["first", "second", "revoked"] {
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some(expected));
        }
        assert!(queue.pop(Duration::ZERO).is_none());
    }

    #[tokio::test]
    async fn retirement_fences_queued_reserved_and_waiting_session_events() {
        for replace in [false, true] {
            let queue = EventQueue::bounded(1, 8, 2, 8);
            ready(update(&queue, "timeline"));
            ready(notify(&queue, "session", "previous"));
            let late = ready(queue.reserve_notification(Some("session_revoked"))).unwrap();
            let mut refresh = pin!(queue.reserve_notification(Some("session")));
            let mut revoked = pin!(queue.reserve_notification(Some("session_revoked")));
            pending(refresh.as_mut());
            pending(revoked.as_mut());
            let command = queue.reserve_reply().unwrap();
            ready(queue.reply(command, "done".into(), || panic!("live command")));
            if replace {
                queue.replace_client(Some("retired".into()));
            } else {
                let logout = queue.reserve_reply().unwrap();
                queue.end_session();
                ready(queue.push(logout, "bye".into()));
            }
            assert!(ready(refresh.as_mut()).is_none());
            assert!(ready(revoked.as_mut()).is_none());
            ready(queue.push(late, "obsolete".into()));
            ready(notify(&queue, "session", "fresh"));
            ready(notify(&queue, "session_revoked", "new revocation"));
            if replace {
                assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("retired"));
            } else {
                assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("done"));
                assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("bye"));
            }
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("fresh"));
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("new revocation"));
            assert!(queue.pop(Duration::ZERO).is_none());
        }
    }

    #[tokio::test]
    async fn stalled_updates_preserve_fifo_and_command_capacity() {
        let queue = EventQueue::bounded(1, 12, 1, 4);
        update(&queue, "event").await;
        let mut next = pin!(update(&queue, "next"));
        pending(next.as_mut());
        let reply = queue.reserve_reply().unwrap();
        assert!(queue.reserve_reply().is_none());
        queue.push(reply, "ok".to_owned()).await;
        assert!(queue.reserve_reply().is_none());
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("event"));
        next.await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("ok"));
        assert!(queue.reserve_reply().is_some());
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("next"));
        assert!(queue.pop(Duration::ZERO).is_none());
    }

    #[tokio::test]
    async fn byte_pressure_drains_an_indivisible_large_frame_alone() {
        let queue = EventQueue::bounded(3, 5, 1, 4);
        update(&queue, "abc").await;
        let mut large = pin!(update(&queue, "oversize"));
        pending(large.as_mut());
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("abc"));
        large.await;
        let mut next = pin!(update(&queue, "d"));
        pending(next.as_mut());
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("oversize"));
        next.await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("d"));
    }

    #[tokio::test]
    async fn signout_retires_updates_but_preserves_pending_replies() {
        let queue = EventQueue::bounded(2, 1, 2, 8);
        let logout = queue.reserve_reply().unwrap();
        update(&queue, "a").await;
        queue
            .push(queue.reserve_reply().unwrap(), "done".into())
            .await;
        let mut waiting_bytes = pin!(update(&queue, "b"));
        pending(waiting_bytes.as_mut());
        let mut waiting_slot = pin!(queue.reserve_update());
        pending(waiting_slot.as_mut());
        queue.end_session();
        assert!(waiting_slot.await.is_none());
        waiting_bytes.await;
        queue.push(logout, "bye".into()).await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("done"));
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("bye"));
        assert!(queue.pop(Duration::ZERO).is_none());
    }

    #[tokio::test]
    async fn signout_fences_encoded_success_blocked_on_reply_bytes() {
        let queue = EventQueue::bounded(1, 1, 3, 5);
        queue
            .push(queue.reserve_reply().unwrap(), "first".into())
            .await;
        let logout = queue.reserve_reply().unwrap();
        let mut old = pin!(
            queue.reply(queue.reserve_reply().unwrap(), "sensitive".into(), || {
                "retired".into()
            },)
        );
        pending(old.as_mut());
        queue.end_session();
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("first"));
        old.await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("retired"));
        queue.push(logout, "ok".into()).await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("ok"));
        assert!(queue.pop(Duration::ZERO).is_none());
    }

    #[tokio::test]
    async fn signout_releases_oversized_waiter_without_draining_older_replies() {
        let queue = EventQueue::bounded(1, 1, 3, 12);
        queue
            .push(queue.reserve_reply().unwrap(), "queued".into())
            .await;
        let mut old = pin!(queue.reply(
            queue.reserve_reply().unwrap(),
            "large private response".into(),
            || "gone".to_owned()
        ));
        pending(old.as_mut());
        let logout = queue.reserve_reply().unwrap();
        queue.end_session();
        let mut ack = pin!(queue.push(logout, "ok".into()));
        // The large waiter has claimed all six remaining bytes at the
        // front of the semaphore. Both new frames fit when it backs out.
        pending(ack.as_mut());
        let mut cx = Context::from_waker(Waker::noop());
        assert!(
            old.as_mut().poll(&mut cx).is_ready(),
            "expired reply retained its byte claim"
        );
        assert!(
            ack.as_mut().poll(&mut cx).is_ready(),
            "logout blocked behind retired data"
        );
        for expected in ["queued", "gone", "ok"] {
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some(expected));
        }
        assert!(queue.pop(Duration::ZERO).is_none());
        queue
            .reply(queue.reserve_reply().unwrap(), "new".into(), || {
                panic!("a new ticket inherited the old retirement")
            })
            .await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("new"));
    }

    #[tokio::test]
    async fn replacement_wakes_every_waiter_without_a_reader() {
        let queue = EventQueue::bounded(1, 1, 3, 1);
        update(&queue, "a").await;
        let late = queue.reserve_reply().unwrap();
        queue
            .push(queue.reserve_reply().unwrap(), "r1".into())
            .await;
        let mut reply = pin!(
            queue.reply(queue.reserve_reply().unwrap(), "r2".into(), || {
                panic!("a replacement retires the entire client")
            })
        );
        pending(reply.as_mut());
        let mut event = pin!(queue.reserve_update());
        pending(event.as_mut());
        queue.replace_client(Some("retired".into()));
        reply.await;
        assert!(event.await.is_none());
        queue
            .reply(late, "obsolete".into(), || {
                panic!("a replaced client must not publish")
            })
            .await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("retired"));
        assert!(queue.pop(Duration::ZERO).is_none());
        update(&queue, "fresh").await;
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("fresh"));
    }
}
