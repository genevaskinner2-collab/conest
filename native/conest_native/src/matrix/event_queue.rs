//! A single FIFO for the FFI reader. Command replies have independent
//! admission and byte capacity, so a busy sync cannot consume their slots.
//! The caller serializes generation changes and admissions under OWNER.
use std::{
    collections::VecDeque,
    sync::{Arc, Condvar, Mutex, MutexGuard},
    time::Duration,
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, watch};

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
    replies: Budget,
    session_ended: watch::Sender<()>,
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
        Self::bounded(4096 - 256 - 1, 12 << 20, 256, 4 << 20)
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
    pub(super) fn reserve_update(&self) -> impl Future<Output = Option<Ticket>> + Send + 'static {
        let budget = self.lock().updates.clone();
        async move {
            Some(Ticket {
                slot: budget.slots.acquire_owned().await.ok()?,
                bytes: budget.bytes,
                limit: budget.limit,
                session: None,
            })
        }
    }

    pub(super) async fn push(&self, ticket: Ticket, wire: String) {
        self.enqueue(ticket, wire, None::<fn() -> String>).await;
    }

    /// Sign-out keeps the client tag but replaces the session. A result
    /// that waited for space must still belong to the same session at
    /// publication. Charge a replacement error against its own size.
    pub(super) async fn reply(
        &self,
        ticket: Ticket,
        wire: String,
        retired: impl FnOnce() -> String,
    ) {
        self.enqueue(ticket, wire, Some(retired)).await;
    }

    async fn enqueue(
        &self,
        mut ticket: Ticket,
        mut wire: String,
        mut retired: Option<impl FnOnce() -> String>,
    ) {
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
                return;
            };
            let mut state = self.lock();
            // Retirement can also race the last permit acquisition.
            if ticket.slot.semaphore().is_closed() {
                return;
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
            return;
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
        state.updates.renew(self.updates);
        state.fifo.retain(|frame| {
            frame
                .permits
                .as_ref()
                .is_none_or(|(slot, _)| !slot.semaphore().is_closed())
        });
    }

    /// On client replacement the old caller has retired its requests.
    /// Close both budgets to wake blocked producers without a reader.
    pub(super) fn replace_client(&self, acknowledgement: Option<String>) {
        let mut state = self.lock();
        state.updates.renew(self.updates);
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

    async fn update(queue: &EventQueue, text: &str) {
        queue
            .push(queue.reserve_update().await.unwrap(), text.to_owned())
            .await;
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
