//! In-memory evidence for validating the *previous* authenticated primary
//! before backup rotation. It is never a substitute for opening a vault.
//! Each proof covers a complete block of context-free rows in the deployed
//! JSON reader. Changed rows and all metadata always go through that reader.
use std::{collections::HashSet, ops::Range};

pub const BLOCK: usize = 10;
pub const MAX_BLOCKS: usize = 16_384;
pub type Proof = [u8; 32];

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Contact,
    Message,
}

pub struct Validation {
    prior: HashSet<Proof>,
    next: Vec<Proof>,
    omit: Vec<Range<usize>>,
}

impl Validation {
    pub fn new(known: &[u8]) -> Option<Self> {
        if !known.len().is_multiple_of(32) || known.len() > MAX_BLOCKS * 32 {
            return None;
        }
        Some(Self {
            prior: known.as_chunks::<32>().0.iter().copied().collect(),
            next: Vec::with_capacity(known.len() / 32),
            omit: Vec::new(),
        })
    }

    /// The parser supplies consecutive, non-overlapping object ranges in
    /// one array. The proof covers the row type, count and every byte
    /// between the start of the first row and end of the last row.
    pub fn array(
        &mut self,
        kind: Kind,
        rows: &[Range<usize>],
        prove: impl FnMut(Kind, usize, Range<usize>) -> Proof,
    ) -> Option<()> {
        if rows.len().div_ceil(BLOCK) > MAX_BLOCKS - self.next.len() {
            return None;
        }
        self.scan_array(kind, rows.iter().cloned().map(Some), prove)
    }

    /// Consume each row boundary as the parser reaches it. An invalid row
    /// is an explicit `None` item, distinct from a clean end of the array.
    /// On any error the entire validation plan must be discarded.
    pub fn scan_array(
        &mut self,
        kind: Kind,
        rows: impl Iterator<Item = Option<Range<usize>>>,
        mut prove: impl FnMut(Kind, usize, Range<usize>) -> Proof,
    ) -> Option<()> {
        let mut rows = rows.fuse();
        let mut start = None;
        let mut kept_end = None;
        let mut last = 0;
        loop {
            let mut first = None;
            let mut count = 0;
            for row in rows.by_ref().take(BLOCK) {
                let row = row?;
                if self.next.len() == MAX_BLOCKS || row.start <= last || row.start >= row.end {
                    return None;
                }
                first.get_or_insert(row.start);
                last = row.end;
                count += 1;
            }
            let Some(first) = first else { break };
            let proof = prove(kind, count, first..last);
            self.next.push(proof);
            if self.prior.contains(&proof) {
                start.get_or_insert(first);
            } else {
                // Remove the following comma when a changed row follows.
                if let Some(from) = start.take() {
                    self.omit.push(from..first);
                }
                kept_end = Some(last);
            }
        }
        if let Some(from) = start {
            // At the end remove the preceding comma, or just the full
            // contents of an unchanged array. Keep both delimiters.
            self.omit.push(kept_end.unwrap_or(from)..last);
        }
        Some(())
    }

    /// Only scratch bytes used for a validation pass may be compacted.
    /// The caller can retain the returned proofs only after that pass
    /// succeeds. Reject the entire plan before modifying any byte.
    pub fn apply(mut self, data: &mut [u8], capacity: usize) -> Option<(usize, Vec<Proof>)> {
        if self.next.len() > capacity {
            return None;
        }
        self.omit.sort_unstable_by_key(|r| r.start);
        let mut cursor = 0;
        for span in &self.omit {
            if span.start < cursor || span.end > data.len() {
                return None;
            }
            cursor = span.end;
        }
        let (mut from, mut to) = (0, 0);
        for span in self.omit {
            data.copy_within(from..span.start, to);
            to += span.start - from;
            from = span.end;
        }
        if from != 0 {
            data.copy_within(from.., to);
        }
        Some((to + data.len() - from, self.next))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn proof(_: Kind, _: usize, range: Range<usize>) -> Proof {
        [(range.start / (BLOCK * 2)) as u8; 32]
    }

    #[test]
    fn every_combination_including_a_short_tail_keeps_valid_separators() {
        let rows: Vec<_> = (0..43).map(|i| 1 + i * 2..2 + i * 2).collect();
        for mask in 0..32 {
            let known: Vec<_> = (0..5)
                .filter(|i| mask & (1 << i) != 0)
                .flat_map(|i| [i as u8; 32])
                .collect();
            let mut plan = Validation::new(&known).unwrap();
            plan.array(Kind::Message, &rows, proof).unwrap();
            let build = |mask: usize| {
                let items: Vec<_> = (0..43)
                    .filter(|i| mask & (1 << (i / BLOCK)) == 0)
                    .map(|i| (i % 10).to_string())
                    .collect();
                format!("[{}]", items.join(",")).into_bytes()
            };
            let mut bytes = build(0);
            let (n, next) = plan.apply(&mut bytes, 5).unwrap();
            assert_eq!(next.len(), 5);
            assert_eq!(bytes[..n], build(mask));
        }
    }

    #[test]
    fn streaming_rows_stop_at_the_first_invalid_or_excess_row() {
        for invalid in [0, BLOCK - 1, BLOCK, BLOCK + 1] {
            let mut plan = Validation::new(&[]).unwrap();
            let rows = (0..).map(|i| {
                assert!(i <= invalid);
                (i != invalid).then_some(1 + i * 2..2 + i * 2)
            });
            assert!(plan.scan_array(Kind::Message, rows, proof).is_none());
        }
        let mut plan = Validation::new(&[]).unwrap();
        plan.next.resize(MAX_BLOCKS - 1, [0; 32]);
        let rows = (0..).map(|i| {
            assert!(i <= BLOCK);
            Some(1 + i * 2..2 + i * 2)
        });
        assert!(plan.scan_array(Kind::Contact, rows, proof).is_none());
    }

    #[test]
    fn rejects_bad_lengths_bounds_and_overlapping_spans_without_writes() {
        assert!(Validation::new(&[1; 31]).is_none());
        assert!(Validation::new(&vec![1; (MAX_BLOCKS + 1) * 32]).is_none());
        for (end, capacity) in [(12, 3), (2, 0), (2, 2)] {
            let mut data = *b"[1]";
            let mut plan = Validation::new(&[0; 32]).unwrap();
            let rows = [1..end, end + 1..end + 2];
            plan.array(Kind::Contact, &rows[..1], proof).unwrap();
            plan.array(Kind::Contact, &rows[..1], proof).unwrap();
            assert!(plan.apply(&mut data, capacity).is_none());
            assert_eq!(&data, b"[1]");
        }
    }
}
