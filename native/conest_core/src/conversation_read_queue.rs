//! Resolve the read recipients of one displayed prefix. The host supplies
//! one row per distinct sender, then streams its current pending queue.
//! Only exact device/message matches carry a sender ordinal. The low bits
//! distinguish the displayed conversation from the sibling device's chat.

pub const BATCH: usize = 512;
pub const MAX_TARGETS: usize = 1 << 29;
const KNOWN: u32 = 1;
const PRIMARY: u32 = 2;
const LINKED: u32 = 4;
const NONEMPTY: u32 = 8;
const CHAT: u32 = 1;
const SOURCE: u32 = 2;
const REPLACING: u32 = 4;

/// During the scan each recipient owns its destination and whether a read
/// is already queued. Finalization returns compact, ordered insertions.
/// A selected sibling uses its own conversation. Group members and the
/// primary direct contact use the displayed conversation.
pub fn reconcile(
    targets: &mut [u32],
    pending: &mut [u32],
    group: bool,
    continuing: bool,
    more: bool,
) -> Option<usize> {
    if !(1..=MAX_TARGETS).contains(&targets.len())
        || pending.len() > BATCH
        || ((continuing || more) && pending.is_empty())
    {
        return None;
    }
    if !continuing {
        for item in targets.iter_mut() {
            let facts = *item;
            if facts > 15 {
                return None;
            }
            *item = if facts & (KNOWN | NONEMPTY) != KNOWN | NONEMPTY {
                0
            } else if group || facts & PRIMARY != 0 {
                CHAT
            } else if facts & LINKED != 0 {
                SOURCE
            } else {
                0
            };
        }
    }
    for row in pending {
        let matches = *row & 3;
        if matches == 0 {
            *row = 0;
            continue;
        }
        let route = targets.get_mut((*row >> 2) as usize)?;
        *row = u32::from(*route & matches != 0);
        if *row != 0 {
            *route |= REPLACING;
        }
    }
    if more {
        return Some(0);
    }
    let mut count = 0;
    let mut primary = None;
    for i in 0..targets.len() {
        let route = targets[i];
        if route == 0 {
            continue;
        }
        if route > 6 || !matches!(route & 3, CHAT | SOURCE) || (group && route & SOURCE != 0) {
            return None;
        }
        let insertion = ((i as u32) << 3) | route;
        if !group && route & CHAT != 0 {
            if primary.replace(insertion).is_some() {
                return None;
            }
        } else {
            targets[count] = insertion;
            count += 1;
        }
    }
    // Keep the deployed secondary-device order before the primary contact.
    if let Some(last) = primary {
        targets[count] = last;
        count += 1;
    }
    Some(count)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn primary_last_and_sibling_chat_bindings_survive_multiple_chunks() {
        let mut targets = [11, 13, 9, 13];
        let mut first = [1, 5, 6, 11, 13];
        let mut next = [3, 5, 14, 14];
        assert_eq!(
            reconcile(&mut targets, &mut first, false, false, true),
            Some(0)
        );
        assert_eq!(first, [1, 0, 1, 0, 0]);
        assert_eq!(
            reconcile(&mut targets, &mut next, false, true, false),
            Some(3)
        );
        assert_eq!(next, [1, 0, 1, 1]);
        assert_eq!(&targets[..3], &[14, 30, 5]);
    }

    #[test]
    fn group_receipts_keep_sender_order_and_skip_unknown_or_empty_messages() {
        let mut targets = [9, 8, 1, 9];
        let mut pending = [2, 5, 11, 13];
        assert_eq!(
            reconcile(&mut targets, &mut pending, true, false, false),
            Some(2)
        );
        assert_eq!(pending, [0, 0, 0, 1]);
        assert_eq!(&targets[..2], &[1, 29]);
    }

    #[test]
    fn invalid_sender_slots_and_incomplete_batches_fail_closed() {
        assert_eq!(reconcile(&mut [11, 11], &mut [], false, false, false), None);
        assert_eq!(reconcile(&mut [9], &mut [5], true, false, false), None);
        assert_eq!(reconcile(&mut [9], &mut [], true, false, true), None);
        assert_eq!(
            reconcile(&mut [9], &mut [0; BATCH + 1], true, false, false),
            None
        );
        assert_eq!(reconcile(&mut [SOURCE], &mut [2], true, true, false), None);
    }
}
