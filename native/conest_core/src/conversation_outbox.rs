//! Select one unit of the live delivery/read queue for one peer and chat.
//! Each distinct urgent message has a slot (1..=64), not each entry.
//! A restored queue may hold arbitrarily many copies of one such message.
//! No device, chat or message identifiers cross this boundary.

const READ: u16 = 1;
const FRESH: u16 = 2;
const DUE: u16 = 4;
const RECOVERY: u16 = 8;
const NEEDS_UPDATE: u16 = 16;
const BUSY: u16 = 32;
const SLOT: u32 = 6;

const SKIP: u16 = 0;
const SELECT: u16 = 1;
const REST: u16 = 2;
const DEFER: u16 = 3;

fn priority(row: u16) -> u64 {
    let slot = row >> SLOT;
    if slot == 0 { 0 } else { 1 << (slot - 1) }
}

fn resting(row: u16, peer_resting: bool) -> bool {
    peer_resting && row & (DUE | RECOVERY) == 0
}

fn ready(row: u16, peer_resting: bool) -> bool {
    let permitted = if peer_resting { RECOVERY } else { FRESH };
    row & (BUSY | NEEDS_UPDATE) == 0 && row & (DUE | permitted) != 0
}

/// Read coverage depends on the complete eligible queue, including later
/// rows. Resolve it before overwriting any inputs. The host can request all
/// eligible entries for retiring or holding an unavailable contact.
pub fn select(
    rows: &mut [u16],
    limit: u32,
    batched: bool,
    peer_resting: bool,
    all: bool,
) -> Option<usize> {
    if limit == 0 || rows.is_empty() {
        return None;
    }
    let mut urgent = 0;
    let mut covered = 0;
    let mut reads = false;
    for &row in rows.iter() {
        if row >> SLOT > 64 {
            return None;
        }
        if all || !ready(row, peer_resting) {
            continue;
        }
        if row & READ != 0 {
            reads = true;
            covered |= priority(row);
        } else {
            urgent |= priority(row);
        }
    }
    urgent &= !covered;
    let capacity = if batched { limit as usize } else { 1 };
    let mut selected = 0;
    for item in rows {
        let row = *item;
        let matches = if urgent != 0 {
            row & READ == 0 && priority(row) & urgent != 0
        } else if reads {
            row & READ != 0 && selected == 0
        } else {
            true
        };
        *item = if resting(row, peer_resting) {
            // Even a concurrent send can leave this conversation waiting
            // for a different conversation's successful recovery probe.
            if row & (FRESH | NEEDS_UPDATE) == FRESH {
                DEFER
            } else {
                REST
            }
        } else if !ready(row, peer_resting) {
            SKIP
        } else if all || (selected < capacity && matches) {
            selected += 1;
            SELECT
        } else {
            SKIP
        };
    }
    Some(selected)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn read_at_tail_covers_every_urgent_duplicate_but_only_when_eligible() {
        let high = FRESH | (64 << SLOT);
        let mut rows = vec![high; 90];
        rows.extend([FRESH | (1 << SLOT), high | READ]);
        let mut busy = rows.clone();
        *busy.last_mut().unwrap() |= BUSY;
        assert_eq!(select(&mut rows, 32, true, false, false), Some(1));
        assert_eq!(rows[90], SELECT);
        assert_eq!(select(&mut busy, 32, true, false, false), Some(32));
        assert_eq!(&busy[..32], &[SELECT; 32]);
        assert!(busy[32..].iter().all(|&row| row == SKIP));
    }

    #[test]
    fn rest_holds_fresh_traffic_but_keeps_retry_and_recovery_distinct() {
        let mut rows = [
            FRESH,
            FRESH | BUSY,
            FRESH | NEEDS_UPDATE,
            0,
            DUE | BUSY,
            RECOVERY | NEEDS_UPDATE,
            DUE,
            RECOVERY,
        ];
        assert_eq!(select(&mut rows, 32, true, true, false), Some(2));
        assert_eq!(rows, [DEFER, DEFER, REST, REST, SKIP, SKIP, SELECT, SELECT]);
    }

    #[test]
    fn one_read_precedes_regular_delivery_and_clear_retains_all_eligible_rows() {
        let mut rows = [FRESH, DUE | READ, FRESH | READ, FRESH | BUSY, RECOVERY];
        let mut clear = rows;
        assert_eq!(select(&mut rows, 32, true, false, false), Some(1));
        assert_eq!(rows, [SKIP, SELECT, SKIP, SKIP, SKIP]);
        assert_eq!(select(&mut clear, 1, false, false, true), Some(3));
        assert_eq!(clear, [SELECT, SELECT, SELECT, SKIP, SKIP]);
    }

    #[test]
    fn invalid_tail_never_publishes_a_prefix() {
        let mut rows = [FRESH, FRESH, 65 << SLOT];
        assert_eq!(select(&mut rows, 4, true, false, false), None);
        assert_eq!(select(&mut rows, 4, true, false, true), None);
        assert_eq!(rows, [FRESH, FRESH, 65 << SLOT]);
    }
}
