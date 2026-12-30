//! Rewrite an immutable chat after locating its first matching message.
//! Unchanged complete pages can stay shared. A removed row must never
//! survive through a shared partial page or inside the decoded prefix.

pub const BATCH: usize = 512;
pub const HEADER: usize = 3;
const PAGE: usize = 128;

#[derive(Clone, Copy, Debug)]
pub struct Rewrite {
    pub length: usize,
    pub first: usize,
    pub prefix: usize,
    pub cursor: usize,
    pub unique: bool,
}

impl Rewrite {
    /// Word zero receives the shared prefix length. Following words are
    /// source spans packed as (start << 32) | length. Only the unproved
    /// suffix needs equality facts, one per row after the reserved header.
    pub fn spans(self, words: &mut [u64]) -> Option<usize> {
        let Self {
            length,
            first,
            prefix,
            cursor,
            unique,
        } = self;
        if length > i32::MAX as usize
            || first >= length
            || prefix > length
            || cursor <= first
            || cursor > length
        {
            return None;
        }
        let start = first + 1;
        let size = words.len().checked_sub(HEADER)?;
        if unique {
            if cursor != start || size != 0 {
                return None;
            }
        } else if size != (length - cursor).min(BATCH) || !(cursor - start).is_multiple_of(BATCH) {
            return None;
        }
        let share = if prefix > first {
            0
        } else {
            first - (first - prefix) % PAGE
        };
        words[0] = share as u64;
        let mut count = 0;
        let mut emit = |words: &mut [u64], low: usize, high: usize| {
            if low < high {
                count += 1;
                words[count] = ((low as u64) << 32) | (high - low) as u64;
            }
        };
        if cursor == start {
            emit(words, share, first);
        }
        if unique {
            emit(words, start, length);
            return Some(count);
        }
        let mut keep = cursor;
        for i in 0..size {
            match words[HEADER + i] {
                0 => continue,
                1 => {
                    emit(words, keep, cursor + i);
                    keep = cursor + i + 1;
                }
                _ => return None,
            }
        }
        emit(words, keep, cursor + size);
        Some(count)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_replaced_row_can_be_held_by_a_shared_prefix() {
        let mut words = [0; HEADER];
        let mut edit = Rewrite {
            length: 720,
            first: 400,
            prefix: 150,
            cursor: 401,
            unique: true,
        };
        assert_eq!(edit.spans(&mut words), Some(2));
        assert_eq!(words, [278, (278 << 32) | 122, (401 << 32) | 319]);
        edit.prefix = 420;
        assert_eq!(edit.spans(&mut words), Some(2));
        assert_eq!(words, [0, 400, (401 << 32) | 319]);
        edit.prefix = 400;
        assert_eq!(edit.spans(&mut words), Some(1));
        assert_eq!(&words[..2], &[400, (401 << 32) | 319]);
    }

    #[test]
    fn duplicate_runs_compact_across_page_boundaries_in_source_order() {
        for first in [0, 1, 126, 127, 128, 129, 511, 512, 1799] {
            for prefix in [0, 64, 128, 510, 1800] {
                let mut edit = Rewrite {
                    length: 1800,
                    first,
                    prefix,
                    cursor: first + 1,
                    unique: false,
                };
                let mut result = Vec::new();
                let removed = |i| i == first || (i > first && (i % 5 == 0 || i % 7 == 0));
                loop {
                    let size = (edit.length - edit.cursor).min(BATCH);
                    let mut page = vec![0; HEADER + size];
                    for i in 0..size {
                        page[HEADER + i] = u64::from(removed(edit.cursor + i));
                    }
                    let count = edit.spans(&mut page).unwrap();
                    if edit.cursor == first + 1 {
                        result.extend(0..page[0] as usize);
                    }
                    for &span in &page[1..1 + count] {
                        let start = (span >> 32) as usize;
                        result.extend(start..start + span as u32 as usize);
                    }
                    edit.cursor += size;
                    if edit.cursor == edit.length {
                        break;
                    }
                }
                assert_eq!(
                    result,
                    (0..1800).filter(|&i| !removed(i)).collect::<Vec<_>>()
                );
            }
        }
    }

    #[test]
    fn rejects_truncated_skipped_and_malformed_suffixes() {
        let valid = Rewrite {
            length: 3,
            first: 0,
            prefix: 0,
            cursor: 1,
            unique: false,
        };
        assert_eq!(valid.spans(&mut [0; 4]), None);
        assert_eq!(valid.spans(&mut [0, 0, 0, 0, 2]), None);
        assert_eq!(Rewrite { cursor: 2, ..valid }.spans(&mut [0; 4]), None);
        assert_eq!(
            Rewrite {
                unique: true,
                ..valid
            }
            .spans(&mut [0; 5]),
            None
        );
        assert_eq!(Rewrite { prefix: 4, ..valid }.spans(&mut [0; 5]), None);
        assert_eq!(
            Rewrite {
                length: usize::MAX,
                ..valid
            }
            .spans(&mut [0; 5]),
            None
        );
        assert_eq!(valid.spans(&mut [0, 0, 0, 1, 1]), Some(0));
    }
}
