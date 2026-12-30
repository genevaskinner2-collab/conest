//! Fold an exact timeline prefix after the host has resolved ties and
//! mixed journal keys. A linked device's timestamp-only read needs no
//! ordering or recipient table at all.

use crate::history_index::{EXCLUDED, READ_BATCH};

pub const FIELDS: usize = 3;
const MAX_MICROS: i64 = 8_640_000_000_000_000_000;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Page {
    pub mark: i64,
    pub last: usize,
    pub senders: usize,
}

fn time(value: i64) -> bool {
    (-MAX_MICROS..=MAX_MICROS).contains(&value)
}

/// Each row has creation time, arrival time (EXCLUDED for an unreadable
/// row) and a page-local sender slot. Keep sender order by first eligible
/// occurrence, replacing its selected ordinal at every later occurrence.
/// The first word of each output row holds that zero-based ordinal.
///
/// The carried mark is an output maximum. Comparing the next page against
/// that maximum instead of the original previous mark would lose senders
/// whose messages arrived earlier than a preceding timeline entry.
pub fn ordered_read(
    rows: &mut [[i64; FIELDS]],
    previous: i64,
    now: i64,
    through: i64,
    mark: i64,
    receipts: bool,
) -> Option<Page> {
    if !(1..=READ_BATCH).contains(&rows.len())
        || !time(now)
        || (previous != EXCLUDED && !time(previous))
        || (through != EXCLUDED && !time(through))
        || (mark != EXCLUDED && (!time(mark) || mark > now))
    {
        return None;
    }
    let mut output = Page {
        mark,
        last: 0,
        senders: 0,
    };
    let mut slots = [u16::MAX; READ_BATCH];
    for ordinal in 0..rows.len() {
        let [created, arrival, sender] = rows[ordinal];
        if !time(created)
            || (arrival != EXCLUDED && !time(arrival))
            || !(0..rows.len() as i64).contains(&sender)
        {
            return None;
        }
        if arrival <= previous || (through != EXCLUDED && created > through) {
            continue;
        }
        output.mark = output.mark.max(arrival.min(now));
        if !receipts {
            continue;
        }
        let slot = &mut slots[sender as usize];
        if *slot == u16::MAX {
            *slot = output.senders as u16;
            output.senders += 1;
        }
        rows[*slot as usize][0] = ordinal as i64;
        output.last = ordinal + 1;
    }
    Some(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn carried_mark_cannot_mask_an_earlier_arrival_or_reorder_senders() {
        let mut rows = [[9, 3, 0], [9, 7, 1], [1, 5, 0], [8, 4, 1], [6, EXCLUDED, 2]];
        let page = ordered_read(&mut rows, 3, 99, EXCLUDED, 80, true).unwrap();
        assert_eq!(
            page,
            Page {
                mark: 80,
                senders: 2,
                last: 4
            }
        );
        assert_eq!([rows[0][0], rows[1][0]], [3, 2]);
    }

    #[test]
    fn timestamp_only_linked_read_ignores_storage_order_and_never_queues() {
        let mut rows = [[2, 55, 0], [3, 999, 0], [-4, 30, 0], [2, 70, 0]];
        assert_eq!(
            ordered_read(&mut rows, EXCLUDED, 100, 2, EXCLUDED, false),
            Some(Page {
                mark: 70,
                senders: 0,
                last: 0
            })
        );
        assert_eq!(
            ordered_read(&mut rows, 70, 100, 2, EXCLUDED, false)
                .unwrap()
                .mark,
            EXCLUDED
        );
        assert_eq!(
            ordered_read(&mut rows, EXCLUDED, 50, 2, EXCLUDED, false)
                .unwrap()
                .mark,
            50
        );
    }

    #[test]
    fn page_accepts_the_full_sender_range_and_rejects_malformed_facts() {
        let mut page = std::array::from_fn::<_, READ_BATCH, _>(|i| [1, -1, i as i64]);
        let result = ordered_read(&mut page, EXCLUDED, 0, EXCLUDED, EXCLUDED, true).unwrap();
        assert_eq!(result.senders, READ_BATCH);
        assert_eq!(result.last, READ_BATCH);
        assert_eq!(result.mark, -1);
        for row in [[EXCLUDED, 0, 0], [0, i64::MAX, 0], [0, 0, -1], [0, 0, 1]] {
            assert_eq!(ordered_read(&mut [row], 0, 1, 1, 1, true), None);
        }
        assert_eq!(ordered_read(&mut [[0; FIELDS]], 0, 0, 1, 1, true), None);
        assert_eq!(ordered_read(&mut [], 0, 1, 1, 1, true), None);
        assert_eq!(
            ordered_read(&mut [[0; FIELDS]; READ_BATCH + 1], 0, 1, 1, 1, true),
            None
        );
    }
}
