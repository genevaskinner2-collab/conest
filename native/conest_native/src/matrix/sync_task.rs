//! A repeated start in the same login must retain its live sync worker.
//! The SDK may already have advanced the sync cursor while an update
//! waits for queue space. Aborting that worker would lose the update.
use std::sync::Mutex;
use tokio::task::JoinHandle;

pub(super) struct SyncTask(Mutex<Option<JoinHandle<()>>>);

impl SyncTask {
    pub(super) const fn new() -> Self {
        Self(Mutex::new(None))
    }

    // The owner serializes start with stop, installation, and retirement.
    pub(super) fn start(&self, spawn: impl FnOnce() -> JoinHandle<()>) {
        let mut current = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if current.as_ref().is_none_or(JoinHandle::is_finished) {
            *current = Some(spawn());
        }
    }

    pub(super) fn stop(&self) {
        let mut current = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(task) = current.take() {
            task.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{super::event_queue::EventQueue, SyncTask};
    use std::{sync::Arc, time::Duration};
    use tokio::sync::oneshot;

    async fn receive(rx: oneshot::Receiver<()>) -> Result<(), oneshot::error::RecvError> {
        tokio::time::timeout(Duration::from_secs(2), rx)
            .await
            .expect("stalled sync worker")
    }

    #[tokio::test]
    async fn repeated_start_preserves_the_pending_batch_under_backpressure() {
        for slots in [1, 2] {
            // First block on a slot, then on bytes with a spare slot.
            let queue = Arc::new(EventQueue::bounded(slots, 8, 1, 8));
            let task = SyncTask::new();
            queue
                .push(queue.reserve_update().await.unwrap(), "timeline".into())
                .await;
            let (started, waiting) = oneshot::channel();
            let (done, finished) = oneshot::channel();
            let worker = queue.clone();
            task.start(|| {
                tokio::spawn(async move {
                    started.send(()).unwrap();
                    let ticket = worker.reserve_update().await.unwrap();
                    worker.push(ticket, "to_device".into()).await;
                    done.send(()).unwrap();
                })
            });
            receive(waiting).await.unwrap();
            task.start(|| panic!("replaced a live sync worker"));
            queue
                .push(queue.reserve_reply().unwrap(), "started".into())
                .await;
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("timeline"));
            receive(finished).await.unwrap();
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("started"));
            assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("to_device"));
            assert!(queue.pop(Duration::ZERO).is_none());
            // A completed worker can still be restarted.
            let (again, restarted) = oneshot::channel();
            task.start(|| tokio::spawn(async move { again.send(()).unwrap() }));
            receive(restarted).await.unwrap();
        }
    }

    #[tokio::test]
    async fn explicit_stop_cancels_the_waiter_and_allows_a_new_owner() {
        let queue = Arc::new(EventQueue::bounded(1, 8, 1, 8));
        let task = SyncTask::new();
        queue
            .push(queue.reserve_update().await.unwrap(), "old".into())
            .await;
        let worker = queue.clone();
        let (entered, waiting) = oneshot::channel();
        let (unexpected, cancelled) = oneshot::channel();
        task.start(|| {
            tokio::spawn(async move {
                entered.send(()).unwrap();
                let _reservation = worker.reserve_update().await;
                unexpected.send(()).unwrap();
            })
        });
        receive(waiting).await.unwrap();
        task.stop();
        assert!(receive(cancelled).await.is_err());
        queue.replace_client(None);
        let fresh = queue.clone();
        let (sent, received) = oneshot::channel();
        task.start(|| {
            tokio::spawn(async move {
                fresh
                    .push(fresh.reserve_update().await.unwrap(), "new".into())
                    .await;
                sent.send(()).unwrap();
            })
        });
        receive(received).await.unwrap();
        assert_eq!(queue.pop(Duration::ZERO).as_deref(), Some("new"));
        assert!(queue.pop(Duration::ZERO).is_none());
    }
}
