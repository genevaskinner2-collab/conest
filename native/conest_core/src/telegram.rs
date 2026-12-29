//! Selection policies for a single TDLib login. Only numeric identities cross
//! the boundary. The caller retains messages, users and revisions.
use std::collections::BTreeSet;

pub const MAX_CONTACTS: usize = 256;
pub const CONTACT_PAGE: usize = 24;
pub const HISTORY_WINDOW: usize = 400;
pub const MAX_ROWS: usize = HISTORY_WINDOW + 100;
const MAX_USER: i64 = (1 << 53) - 1;

#[derive(Debug, PartialEq, Eq)]
pub struct Selection {
    pub count: usize,
    /// Another contact page exists or older messages left the live window.
    pub more: bool,
}

/// Preserve TDLib relevance and count unique selectable peers, including
/// across page boundaries. Saved Messages has its own action.
pub fn directory(actor: i64, offset: usize, ids: &[i64], indices: &mut [u32]) -> Option<Selection> {
    if !(1..=MAX_USER).contains(&actor)
        || offset > ids.len()
        || ids.len() > MAX_CONTACTS
        || indices.len() < ids.len()
    {
        return None;
    }
    let mut seen = BTreeSet::new();
    let mut count = 0;
    for (index, &id) in ids.iter().enumerate() {
        if id == actor || !(1..=MAX_USER).contains(&id) || !seen.insert(id) || seen.len() <= offset
        {
            continue;
        }
        if count == CONTACT_PAGE {
            return Some(Selection { count, more: true });
        }
        indices[count] = index as u32;
        count += 1;
    }
    Some(Selection { count, more: false })
}

/// The input is the live cache followed by the accepted TDLib page. Later
/// versions win by identity. Retain the newest distinct messages in ascending
/// order. A replacement alone must never invalidate a completed history.
pub fn history(ids: &[i64], indices: &mut [u32]) -> Option<Selection> {
    if ids.len() > MAX_ROWS || indices.len() < ids.len() {
        return None;
    }
    let order = &mut indices[..ids.len()];
    for (i, slot) in order.iter_mut().enumerate() {
        *slot = i as u32;
    }
    order.sort_unstable_by_key(|&i| (ids[i as usize], i));
    let mut unique = 0;
    for i in 0..order.len() {
        let index = order[i];
        if i + 1 == order.len() || ids[index as usize] != ids[order[i + 1] as usize] {
            order[unique] = index;
            unique += 1;
        }
    }
    let skip = unique.saturating_sub(HISTORY_WINDOW);
    order.copy_within(skip..unique, 0);
    Some(Selection {
        count: unique - skip,
        more: skip != 0,
    })
}

pub const MAX_CHATS: usize = 3000;

#[derive(Debug, PartialEq, Eq)]
pub struct DialogOrder {
    pub count: usize,
    /// Existing clients maintain a deployed order for equal positions.
    pub ties: bool,
}

/// Order all list rows, or only writable non-origin private chats and
/// groups. Saved Messages is handled independently of its list position.
pub fn dialogs(keys: &[i64], targets: Option<&[u8]>, indices: &mut [u32]) -> Option<DialogOrder> {
    if keys.len() > MAX_CHATS
        || keys.len() > indices.len()
        || targets.is_some_and(|flags| flags.len() != keys.len())
    {
        return None;
    }
    let mut count = 0;
    for (i, &order) in keys.iter().enumerate() {
        if let Some(flags) = targets {
            const WRITABLE: u8 = 8;
            const ORIGIN: u8 = 16;
            let f = flags[i];
            let kind = f & 7;
            if order <= 0
                || !matches!(kind, 1 | 2)
                || f & WRITABLE == 0
                || f & ORIGIN != 0
                || f & !31 != 0
            {
                continue;
            }
        }
        indices[count] = i as u32;
        count += 1;
    }
    let order = &mut indices[..count];
    order.sort_unstable_by_key(|&i| (std::cmp::Reverse(keys[i as usize]), i));
    let ties = order
        .windows(2)
        .any(|p| keys[p[0] as usize] == keys[p[1] as usize]);
    Some(DialogOrder { count, ties })
}

#[cfg(test)]
mod dialog_tests {
    use super::*;
    #[test]
    fn only_listed_writeable_peers_are_forwarding_targets() {
        let keys = [0, 3, 10, 4, 5, 6, 8, 8, i64::MAX, i64::MIN];
        let mut out = [0; 10];
        let all = dialogs(&keys, None, &mut out).unwrap();
        assert_eq!(all.count, 10);
        assert!(all.ties);
        assert_eq!(out, [8, 2, 6, 7, 5, 4, 3, 1, 0, 9]);
        let flags = [9, 9, 10, 1, 2, 8, 25, 26, 41, 9];
        let filtered = dialogs(&keys, Some(&flags), &mut out).unwrap();
        assert_eq!(filtered.count, 2);
        assert!(!filtered.ties);
        assert_eq!(&out[..2], &[2, 1]);
        assert!(dialogs(&keys, Some(&flags[..2]), &mut out).is_none());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_cursor_does_not_count_hidden_or_repeated_peers() {
        let mut ids = vec![0, -1, MAX_USER + 1, 200, 8, 8];
        ids.extend(1..=25);
        let mut out = vec![0; ids.len()];
        assert_eq!(
            directory(200, 0, &ids, &mut out),
            Some(Selection {
                count: 24,
                more: true
            })
        );
        assert_eq!(out[0], 4);
        assert_eq!(ids[out[23] as usize], 24);
        assert_eq!(
            directory(200, 24, &ids, &mut out),
            Some(Selection {
                count: 1,
                more: false
            })
        );
        assert_eq!(ids[out[0] as usize], 25);
        assert!(directory(0, 0, &ids, &mut out).is_none());
        assert!(directory(200, 0, &ids, &mut []).is_none());
    }

    #[test]
    fn newest_revision_wins_before_the_retention_limit_is_applied() {
        let mut ids: Vec<_> = (1..=400).collect();
        ids.extend([75, 4, 75]);
        let mut out = [0; MAX_ROWS];
        assert_eq!(
            history(&ids, &mut out),
            Some(Selection {
                count: 400,
                more: false
            })
        );
        assert_eq!((out[3], out[74]), (401, 402));
        ids.extend([i64::MAX, 0, i64::MIN, 401]);
        assert_eq!(
            history(&ids, &mut out),
            Some(Selection {
                count: 400,
                more: true
            })
        );
        assert_eq!(
            (ids[out[0] as usize], ids[out[399] as usize]),
            (3, i64::MAX)
        );
        assert!(
            out[..400]
                .windows(2)
                .all(|pair| ids[pair[0] as usize] < ids[pair[1] as usize])
        );
        assert!(history(&[0; MAX_ROWS + 1], &mut out).is_none());
    }
}
