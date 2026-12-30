//! Volatile, per-profile evidence about previous deliveries. Keys are opaque
//! UTF-16 identifiers. No message bodies or private endpoint paths are needed.
use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;

const ACK_US: i64 = 8_000_000;
const FORGET_US: i64 = 600_000_000;
const REFRESH_US: i64 = 1_800_000_000;
type Key = Arc<[u16]>;

/// Evict in modification order, without collecting stale queue entries on
/// repeated updates of one hot key. Lookups never extend retention.
struct Recent<V, const N: usize> {
    rows: HashMap<Key, (u64, V)>,
    order: BTreeMap<u64, Key>,
    next: u64,
}

impl<V, const N: usize> Default for Recent<V, N> {
    fn default() -> Self {
        Self {
            rows: HashMap::new(),
            order: BTreeMap::new(),
            next: 0,
        }
    }
}

impl<V: Default, const N: usize> Recent<V, N> {
    fn get(&self, key: &[u16]) -> Option<&V> {
        self.rows.get(key).map(|p| &p.1)
    }
    fn remove(&mut self, key: &[u16]) {
        if let Some((id, _)) = self.rows.remove(key) {
            self.order.remove(&id);
        }
    }
    fn edit(&mut self, key: &[u16]) -> &mut V {
        self.next = self.next.wrapping_add(1);
        let id = self.next;
        if let Some((k, (prior, _))) = self.rows.get_key_value(key) {
            self.order.remove(prior);
            self.order.insert(id, k.clone());
            let row = self.rows.get_mut(key).unwrap();
            row.0 = id;
            return &mut row.1;
        }
        if self.rows.len() == N {
            let (_, oldest) = self.order.pop_first().unwrap();
            self.rows.remove(&oldest);
        }
        let k = Key::from(key);
        self.order.insert(id, k.clone());
        &mut self.rows.entry(k).or_insert_with(|| (id, V::default())).1
    }
}

type Routes<T> = Vec<(Key, T)>;
fn record<T>(rows: &mut Routes<T>, route: &[u16], value: T, cap: usize, replace: bool) {
    if let Some((_, stored)) = rows.iter_mut().find(|p| &*p.0 == route) {
        if replace {
            *stored = value;
        }
    } else if rows.len() < cap {
        rows.push((route.into(), value));
    }
}

#[derive(Default)]
pub struct RouteEvidence {
    sent: Recent<Routes<u32>, 4096>,
    probes: HashMap<Key, Key>,
    replies: Recent<Vec<i64>, 4096>,
    capabilities: Recent<i64, 4096>,
    confirmed: Recent<u32, 2048>,
    stores: Recent<Routes<i64>, 2048>,
    unanswered: Recent<Routes<i64>, 4096>,
}

impl RouteEvidence {
    /// Only the registered recipient can consume a pending probe. The
    /// caller checks the profile and contact binding before applying a reply.
    pub fn start_probe(&mut self, peer: &[u16], id: &[u16]) -> bool {
        if self.probes.len() >= 64 || self.probes.contains_key(id) {
            return false;
        }
        self.probes.insert(id.into(), peer.into());
        true
    }
    pub fn matches_probe(&self, peer: &[u16], id: &[u16]) -> bool {
        self.probes.get(id).is_some_and(|p| p.as_ref() == peer)
    }
    pub fn finish_probe(&mut self, peer: &[u16], id: &[u16]) -> bool {
        if !self.matches_probe(peer, id) {
            return false;
        }
        self.probes.remove(id);
        true
    }
    /// The preflight avoids opening over-budget requests. Commit repeats
    /// the check after async decryption so a concurrent batch cannot overrun.
    pub fn admit_reply(&mut self, peer: &[u16], now: i64, commit: bool) -> bool {
        let recent = |then: &i64| (0..60_000_000).contains(&now.saturating_sub(*then));
        if self
            .replies
            .get(peer)
            .is_some_and(|times| times.len() >= 30 && times.iter().all(recent))
        {
            return false;
        }
        if commit {
            let times = self.replies.edit(peer);
            times.retain(recent);
            times.push(now);
        }
        true
    }
    /// 0 = wait window elapsed, 1 = an answer may still arrive, 2 = ask.
    pub fn capabilities(&mut self, peer: &[u16], now: i64) -> i32 {
        if let Some(last) = self.capabilities.get(peer) {
            let dt = now.saturating_sub(*last);
            if (0..60_000_000).contains(&dt) {
                return i32::from(dt < 20_000_000);
            }
        }
        *self.capabilities.edit(peer) = now;
        2
    }
    pub fn confirmed_count(&self) -> usize {
        self.confirmed.rows.len()
    }
    pub fn confirmed(&self, message: &[u16]) -> bool {
        self.confirmed.get(message).is_some()
    }
    pub fn handed_off(&self, message: &[u16]) -> bool {
        self.sent.get(message).is_some()
    }
    pub fn stored(&mut self, message: &[u16], route: &[u16], now: i64) {
        if !self.confirmed(message) {
            record(self.stores.edit(message), route, now, 16, true);
        }
    }
    pub fn stores(
        &self,
        message: &[u16],
        fresh_at: Option<i64>,
    ) -> impl Iterator<Item = &[u16]> + use<'_> {
        self.stores
            .get(message)
            .into_iter()
            .flatten()
            .filter_map(move |(route, time)| {
                fresh_at
                    .is_none_or(|now| (0..REFRESH_US).contains(&now.saturating_sub(*time)))
                    .then_some(route.as_ref())
            })
    }
    pub fn sent(&mut self, peer: &[u16], message: &[u16], route: &[u16], family: u32, now: i64) {
        if self
            .confirmed
            .get(message)
            .is_some_and(|known| family == 0 || known & family != 0)
        {
            return;
        }
        record(self.sent.edit(message), route, family, 16, true);
        let rows = self.unanswered.edit(peer);
        rows.retain(|(_, since)| (0..=FORGET_US).contains(&now.saturating_sub(*since)));
        record(rows, route, now, 64, false);
    }
    pub fn confirm(&mut self, peer: &[u16], message: &[u16], families: u32) {
        self.stores.remove(message);
        *self.confirmed.edit(message) |= families;
        let Some((_, sent)) = self.sent.rows.get_mut(message) else {
            return;
        };
        let pending = self.unanswered.rows.get_mut(peer);
        if let Some((_, pending)) = pending {
            pending.retain(|(route, _)| {
                !sent
                    .iter()
                    .any(|(key, family)| (*family == 0 || families & *family != 0) && key == route)
            });
            if pending.is_empty() {
                self.unanswered.remove(peer);
            }
        }
        sent.retain(|(_, family)| *family != 0 && families & *family == 0);
        if sent.is_empty() {
            self.sent.remove(message);
        }
    }
    pub fn probe(&mut self, peer: &[u16], route: &[u16], now: i64, answered: bool) {
        if answered {
            if let Some((_, pending)) = self.unanswered.rows.get_mut(peer) {
                pending.retain(|(k, _)| k.as_ref() != route);
                if pending.is_empty() {
                    self.unanswered.remove(peer);
                }
            }
        } else {
            record(
                self.unanswered.edit(peer),
                route,
                now.saturating_sub(ACK_US),
                64,
                true,
            );
        }
    }
    pub fn suspects(&mut self, peer: &[u16], now: i64) -> impl Iterator<Item = &[u16]> + use<'_> {
        // After a clock rollback stale observations cannot indefinitely
        // postpone an available path or suppress a store refresh.
        if let Some((_, rows)) = self.unanswered.rows.get_mut(peer) {
            rows.retain(|(_, since)| (0..=FORGET_US).contains(&now.saturating_sub(*since)));
            if rows.is_empty() {
                self.unanswered.remove(peer);
            }
        }
        self.unanswered
            .get(peer)
            .into_iter()
            .flatten()
            .filter_map(move |(key, since)| {
                (now.saturating_sub(*since) >= ACK_US).then_some(key.as_ref())
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const PEER: &[u16] = &[100];
    const ID: &[u16] = &[200];
    const A: &[u16] = &[300];
    const B: &[u16] = &[400];
    #[test]
    fn probe_slots_require_the_expected_peer_and_are_single_use() {
        let mut table = RouteEvidence::default();
        for n in 0..64 {
            assert!(table.start_probe(PEER, &[n]));
        }
        assert!(!table.start_probe(A, ID));
        assert!(!table.finish_probe(A, &[5]));
        assert!(table.matches_probe(PEER, &[5]));
        assert!(table.finish_probe(PEER, &[5]));
        assert!(!table.finish_probe(PEER, &[5]));
        assert!(!table.start_probe(A, &[17]));
        assert!(table.start_probe(A, ID));
    }
    #[test]
    fn probe_budgets_are_per_recipient_and_rechecked_after_decryption() {
        let mut table = RouteEvidence::default();
        for _ in 0..60 {
            assert!(table.admit_reply(A, 0, false));
        }
        for i in 0..30 {
            assert!(table.admit_reply(A, i, true));
        }
        assert!(!table.admit_reply(A, 59_999_999, true));
        assert!(table.admit_reply(B, 59_999_999, true));
        assert!(table.admit_reply(A, 60_000_000, true));
        assert!(!table.admit_reply(A, 60_000_000, true));
        assert!(table.admit_reply(A, -1, true));
        assert_eq!(table.capabilities(A, 0), 2);
        assert_eq!(table.capabilities(A, 19_999_999), 1);
        assert_eq!(table.capabilities(A, 20_000_000), 0);
        assert_eq!(table.capabilities(A, 60_000_000), 2);
        assert_eq!(table.capabilities(A, 0), 2);
    }
    #[test]
    fn confirmations_do_not_prove_an_unrelated_path() {
        let mut table = RouteEvidence::default();
        table.sent(PEER, ID, A, 1, 0);
        table.sent(PEER, ID, B, 2, 1);
        table.stored(ID, &[77], 2);
        table.confirm(PEER, ID, 1);
        table.sent(PEER, ID, A, 1, 50);
        table.stored(ID, &[78], 51);
        assert!(table.confirmed(ID) && table.handed_off(ID));
        assert_eq!(table.stores(ID, None).count(), 0);
        assert_eq!(table.suspects(PEER, ACK_US).count(), 0);
        assert_eq!(table.suspects(PEER, ACK_US + 1).collect::<Vec<_>>(), [B]);
        table.confirm(PEER, ID, u32::MAX);
        assert!(!table.handed_off(ID));
        assert_eq!(table.suspects(PEER, ACK_US + 1).count(), 0);
    }
    #[test]
    fn store_refresh_is_independent_and_survives_a_full_slot() {
        let mut table = RouteEvidence::default();
        for n in 0..17 {
            table.stored(ID, &[n], 0);
        }
        table.stored(ID, &[8], 1);
        assert_eq!(table.stores(ID, None).count(), 16);
        assert_eq!(
            table.stores(ID, Some(REFRESH_US)).collect::<Vec<_>>(),
            [&[8]]
        );
        assert_eq!(table.stores(ID, Some(-1)).count(), 0);
    }
    #[test]
    fn delayed_and_missing_replies_have_a_finite_lifetime() {
        let mut table = RouteEvidence::default();
        table.probe(PEER, A, 0, false);
        table.sent(PEER, ID, B, 2, 0);
        assert_eq!(table.suspects(PEER, 0).collect::<Vec<_>>(), [A]);
        table.probe(PEER, A, 10, true);
        assert_eq!(table.suspects(PEER, FORGET_US).collect::<Vec<_>>(), [B]);
        assert_eq!(table.suspects(PEER, FORGET_US + 1).count(), 0);
        table.probe(PEER, B, 200_000_000, false);
        assert_eq!(table.suspects(PEER, 0).count(), 0);
    }
    #[test]
    fn repeated_confirmations_do_not_accumulate_stale_eviction_keys() {
        let mut table = RouteEvidence::default();
        for i in 0..4096 {
            table.confirm(PEER, &[i], 1);
            table.confirm(PEER, ID, 2);
        }
        assert!(table.confirmed(ID));
        assert_eq!(table.confirmed_count(), 2048);
        assert_eq!(table.confirmed.order.len(), 2048);
        assert!(!table.confirmed(&[0]));
    }
}
