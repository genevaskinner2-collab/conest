//! Conservative reconciliation of bounded accounting checkpoints.
//! Owner authentication and file publication belong to the vault adapter.
//! Inputs contain no keys, message bodies, clocks or external callbacks.

pub const QUOTA_WORDS: usize = 2 + 32 * 8;
pub const SERVICE_WORDS: usize = 1 + 32 * (2 + 170 + 300);
const LIMITS: [i64; 4] = [256 << 20, 256 << 20, 1024 << 20, 1024 << 20];
const MAX_STAMP: i64 = 8_640_000_000_000_000_000;

#[derive(Clone, Debug)]
struct Quota {
    day: i64,
    rows: Vec<([i64; 4], [i64; 4])>,
}

impl Quota {
    fn decode(words: &[i64]) -> Option<Self> {
        if words.len() < 2
            || words.len() > QUOTA_WORDS
            || !(0..=100_000_000).contains(&words[0])
            || !(0..=32).contains(&words[1])
            || words.len() != 2 + words[1] as usize * 8
        {
            return None;
        }
        let mut rows = Vec::with_capacity(words[1] as usize);
        let mut totals = [0; 4];
        for row in words[2..].chunks_exact(8) {
            let peer: [i64; 4] = row[..4].try_into().ok()?;
            if rows.iter().any(|(key, _)| *key == peer) {
                return None;
            }
            let used: [i64; 4] = row[4..].try_into().ok()?;
            for i in 0..4 {
                if used[i] < 0 || used[i] > LIMITS[i] - totals[i] {
                    return None;
                }
                totals[i] += used[i];
            }
            rows.push((peer, used));
        }
        Some(Self {
            day: words[0],
            rows,
        })
    }

    fn encode(&self) -> Vec<i64> {
        let mut words = Vec::with_capacity(2 + self.rows.len() * 8);
        words.extend([self.day, self.rows.len() as i64]);
        for (peer, used) in &self.rows {
            words.extend(peer);
            words.extend(used);
        }
        words
    }

    fn merge(mut self, other: Self) -> Option<Self> {
        if self.day != other.day {
            return Some(if self.day > other.day { self } else { other });
        }
        for (peer, used) in other.rows {
            if let Some((_, prior)) = self.rows.iter_mut().find(|(key, _)| *key == peer) {
                for i in 0..4 {
                    prior[i] = prior[i].max(used[i]);
                }
            } else {
                if self.rows.len() == 32 {
                    return None;
                }
                self.rows.push((peer, used));
            }
        }
        // Per-peer maxima can exceed the shared allowance even though each
        // original checkpoint was valid. Closing is safer than truncation.
        let encoded = self.encode();
        Self::decode(&encoded)
    }
}

#[derive(Clone, Debug)]
struct Service {
    rows: Vec<(Vec<i64>, Vec<i64>)>,
}

impl Service {
    fn decode(words: &[i64]) -> Option<Self> {
        if words.is_empty() || words.len() > SERVICE_WORDS || !(0..=32).contains(&words[0]) {
            return None;
        }
        let mut rest = &words[1..];
        let mut rows = Vec::with_capacity(words[0] as usize);
        for _ in 0..words[0] {
            let (&len, tail) = rest.split_first()?;
            if !(1..=170).contains(&len) || tail.len() < len as usize + 1 {
                return None;
            }
            let (peer, tail) = tail.split_at(len as usize);
            if peer.iter().any(|x| !(0..=65535).contains(x))
                || rows
                    .iter()
                    .any(|(key, _): &(Vec<i64>, Vec<i64>)| key == peer)
            {
                return None;
            }
            let (&count, tail) = tail.split_first()?;
            if !(0..=300).contains(&count) || tail.len() < count as usize {
                return None;
            }
            let (stamps, tail) = tail.split_at(count as usize);
            if stamps.iter().any(|x| !(0..=MAX_STAMP).contains(x))
                || stamps.windows(2).any(|x| x[0] > x[1])
            {
                return None;
            }
            rows.push((peer.to_vec(), stamps.to_vec()));
            rest = tail;
        }
        if !rest.is_empty() {
            return None;
        }
        Some(Self { rows })
    }

    fn encode(&self) -> Vec<i64> {
        let mut words = vec![self.rows.len() as i64];
        for (peer, stamps) in &self.rows {
            words.push(peer.len() as i64);
            words.extend(peer);
            words.push(stamps.len() as i64);
            words.extend(stamps);
        }
        words
    }

    fn merge(mut self, other: Self) -> Option<Self> {
        for (peer, stamps) in other.rows {
            if let Some((_, prior)) = self.rows.iter_mut().find(|(key, _)| *key == peer) {
                *prior = merge_stamps(prior, &stamps)?;
            } else {
                if self.rows.len() == 32 {
                    return None;
                }
                self.rows.push((peer, stamps));
            }
        }
        Some(self)
    }
}

fn merge_stamps(a: &[i64], b: &[i64]) -> Option<Vec<i64>> {
    let (mut i, mut j) = (0, 0);
    let mut result = Vec::with_capacity(a.len().max(b.len()));
    while i < a.len() || j < b.len() {
        let at = match (a.get(i), b.get(j)) {
            (Some(x), Some(y)) => *x.min(y),
            (Some(x), None) => *x,
            (None, Some(y)) => *y,
            _ => break,
        };
        let (start_i, start_j) = (i, j);
        while a.get(i) == Some(&at) {
            i += 1;
        }
        while b.get(j) == Some(&at) {
            j += 1;
        }
        let copies = (i - start_i).max(j - start_j);
        if copies > 300 - result.len() {
            return None;
        }
        result.extend(std::iter::repeat_n(at, copies));
    }
    Some(result)
}

/// Reconcile two complete, owner-validated records. Kind zero is byte quota,
/// kind one is the history service journal. Invalid or overfull state closes.
pub fn merge(kind: u8, a: &[i64], b: &[i64]) -> Option<Vec<i64>> {
    match kind {
        0 => Some(Quota::decode(a)?.merge(Quota::decode(b)?)?.encode()),
        1 => Some(Service::decode(a)?.merge(Service::decode(b)?)?.encode()),
        _ => None,
    }
}

/// A generation of zero denotes an old, unmarked image. A negative one
/// means the adapter could not authenticate the record in this scope.
/// The active carrier is the single own-device history budget across routes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
pub enum Recovery {
    Legacy = 0,
    Matched = 1,
    Advanced = 2,
    HoldMetered = 3,
}

const MAX_GENERATION: i64 = 0x1f_ffff_ffff_ffff;
const SAME_LINEAGE: i64 = 1;
const SAME_DIGEST: i64 = 2;
const RECEIPT_LINEAGE: i64 = 4;
const RECEIPT_DIGEST: i64 = 8;

/// Compare authenticated records only. Scope, carrier and content digests
/// are authenticated by the vault adapter. A generation may advance before
/// the primary file does. Its matching independent receipt then supersedes
/// a stale backup, including a refund already committed by the owner.
pub fn recover(
    primary: (i64, i64),
    checkpoint: (i64, i64),
    receipt: (i64, i64),
    matches: i64,
) -> Recovery {
    use Recovery::*;
    if !(0..=15).contains(&matches) {
        return HoldMetered;
    }
    for (generation, day) in [primary, checkpoint, receipt] {
        if !(0..=MAX_GENERATION).contains(&generation)
            || (generation == 0 && day != -1)
            || (generation > 0 && !(0..=100_000_000).contains(&day))
        {
            return HoldMetered;
        }
    }
    if primary.0 == 0 && checkpoint.0 == 0 && receipt.0 == 0 {
        return Legacy;
    }
    let required = RECEIPT_LINEAGE | RECEIPT_DIGEST;
    if checkpoint.0 == 0 || checkpoint != receipt || matches & required != required {
        return HoldMetered;
    }
    if primary.0 == 0 {
        // Old writers drop optional fields. Both independently authenticated
        // records still have to agree even when the primary has no marker.
        return Matched;
    }
    if matches & SAME_LINEAGE == 0 || primary.0 > checkpoint.0 {
        return HoldMetered;
    }
    if primary.0 < checkpoint.0 {
        return Advanced;
    }
    if primary.1 == checkpoint.1 && matches & SAME_DIGEST != 0 {
        Matched
    } else {
        HoldMetered
    }
}

const SETTLED: i64 = 1;
const RETIRED: i64 = 2;
const REFUND: i64 = 4;

/// Keep committed bytes and every outstanding reservation in spent. Only
/// a live, unused ticket can return bytes. A confirmed grant remains reusable
/// until a clean flush. Results pack the new spent and covered byte counts.
pub fn settle(
    flags: i64,
    ticket: i64,
    generation: i64,
    spent: i64,
    covered: i64,
    durable: i64,
    bytes: i64,
) -> i64 {
    if !(0..=7).contains(&flags) || ticket < 0 || generation < 0 {
        return -2;
    }
    if flags & (SETTLED | RETIRED) != 0 || ticket != generation {
        return -1;
    }
    if !(1..=1 << 30).contains(&covered)
        || !(0..=covered).contains(&durable)
        || !(1..=covered).contains(&spent)
        || !(1..=spent).contains(&bytes)
    {
        return -2;
    }
    if flags & REFUND == 0 {
        return (spent << 32) | covered;
    }
    let remaining = spent - bytes;
    (remaining << 32) | remaining.max(durable)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn quota(day: i64, peer: i64, bytes: i64) -> Vec<i64> {
        vec![day, 1, peer, 0, 0, 0, 0, 0, bytes, 0]
    }
    fn service(stamps: &[i64]) -> Vec<i64> {
        [vec![1, 1, 112, stamps.len() as i64], stamps.to_vec()].concat()
    }
    #[test]
    fn quota_is_idempotent_and_preserves_partial_refunds() {
        let a = quota(20, 3, 100);
        assert_eq!(merge(0, &a, &a), Some(a.clone()));
        assert_eq!(merge(0, &a, &quota(20, 3, 25)), Some(a.clone()));
        assert_eq!(merge(0, &quota(20, 3, 25), &a), Some(a));
    }
    #[test]
    fn clock_reversal_never_retires_a_newer_day() {
        let old = quota(19, 3, 100);
        let new = quota(20, 3, 25);
        assert_eq!(merge(0, &old, &new), Some(new.clone()));
        assert_eq!(merge(0, &new, &old), Some(new));
    }
    #[test]
    fn independent_peers_share_the_limit() {
        assert!(merge(0, &quota(20, 1, 1 << 30), &quota(20, 2, 1)).is_none());
        let merged = merge(0, &quota(20, 1, 5), &quota(20, 2, 7)).unwrap();
        assert_eq!(merged[1], 2);
    }
    #[test]
    fn service_merges_multiplicity_instead_of_double_counting() {
        assert_eq!(
            merge(1, &service(&[1, 1, 3]), &service(&[1, 2, 2, 3])),
            Some(service(&[1, 1, 2, 2, 3]))
        );
        assert!(merge(1, &service(&[1; 300]), &service(&[2])).is_none());
    }
    #[test]
    fn decoders_reject_malformed_and_unbounded_records() {
        for words in [vec![], vec![-1], vec![33], vec![0, 1], vec![100_000_001, 0]] {
            assert!(merge(0, &words, &quota(20, 1, 1)).is_none());
        }
        assert!(merge(0, &quota(20, 1, -1), &quota(20, 1, 1)).is_none());
        assert!(merge(1, &service(&[2, 1]), &service(&[1])).is_none());
        assert!(merge(1, &service(&[-1]), &service(&[1])).is_none());
        assert!(merge(1, &service(&[MAX_STAMP + 1]), &service(&[1])).is_none());
        assert!(merge(1, &[1, 171], &service(&[1])).is_none());
        assert!(merge(1, &[0, 4], &service(&[1])).is_none());
        assert!(merge(2, &[], &[]).is_none());
    }
    #[test]
    fn full_service_table_remains_bounded() {
        let mut all = vec![32];
        for peer in 0..32 {
            all.extend([1, peer, 1, 10]);
        }
        assert_eq!(merge(1, &all, &all), Some(all.clone()));
        assert!(merge(1, &all, &[1, 1, 32, 1, 11]).is_none());
    }

    #[test]
    fn only_a_matching_receipt_can_recover_an_enrolled_budget() {
        use Recovery::*;
        let missing = (0, -1);
        let invalid = (-1, -1);
        let old = (7, 50);
        let current = (8, 50);
        assert_eq!(recover(missing, missing, missing, 0), Legacy);
        assert_eq!(recover(missing, current, current, 12), Matched);
        assert_eq!(recover(current, current, current, 15), Matched);
        assert_eq!(recover(old, current, current, 13), Advanced);
        assert_eq!(recover(old, (8, 49), (8, 49), 13), Advanced);
        for (primary, ledger, receipt, bits) in [
            (missing, current, old, 15),
            (current, old, old, 15),
            (current, current, (8, 49), 15),
            ((8, 49), current, current, 15),
            (current, current, current, 14),
            (current, current, current, 13),
            (old, current, current, 12),
            (current, current, current, 11),
            (current, current, current, 7),
            (current, current, current, 16),
            (current, missing, missing, 0),
            (missing, missing, current, 0),
            (missing, current, missing, 0),
            (invalid, current, current, 15),
            (old, invalid, current, 15),
            (old, current, invalid, 15),
            (missing, invalid, missing, 0),
            ((0, 3), missing, missing, 0),
            (missing, (1, -1), (1, -1), 12),
            (missing, (1, 100_000_001), (1, 100_000_001), 12),
            (missing, (i64::MAX, 1), (i64::MAX, 1), 12),
        ] {
            assert_eq!(recover(primary, ledger, receipt, bits), HoldMetered);
        }
    }

    #[test]
    fn settlement_cannot_return_charged_or_outstanding_bytes_twice() {
        let spent = 7 << 20;
        let ceiling = 8 << 20;
        assert_eq!(
            settle(0, 2, 2, spent, ceiling, ceiling, 1),
            (spent << 32) | ceiling
        );
        assert_eq!(
            settle(REFUND, 2, 2, spent + 1, ceiling, ceiling, 1),
            (spent << 32) | ceiling
        );
        assert_eq!(
            settle(REFUND, 2, 2, spent + 1, ceiling, 0, 1),
            (spent << 32) | spent
        );
        assert_eq!(settle(REFUND, 2, 2, 1, 1, 0, 1), 0);
        for flags in [SETTLED, RETIRED, SETTLED | REFUND, RETIRED | REFUND] {
            assert_eq!(settle(flags, 2, 2, 0, 0, 0, 1), -1);
        }
        assert_eq!(settle(REFUND, 2, 3, 0, 0, 0, 1), -1);
        for args in [
            (8, 1, 1, 0, 1),
            (REFUND, 1, 1, 0, 2),
            (REFUND, 1, 1, 2, 1),
            (REFUND, 2, 1, 0, 1),
            (REFUND, 0, 0, 0, 0),
            (REFUND, 1, i64::MAX, 0, 1),
        ] {
            assert_eq!(settle(args.0, 2, 2, args.1, args.2, args.3, args.4), -2);
        }
    }
}
