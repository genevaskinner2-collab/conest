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
}
