//! Page locally known Matrix user IDs without loading profiles or presences
//! for the entire room. A cursor is the final ID on the previous page.
use matrix_sdk::ruma::{OwnedUserId, UserId};

const PAGE_SIZE: usize = 64;

pub struct Page {
    pub ids: Vec<OwnedUserId>,
    pub next: Option<OwnedUserId>,
}

pub fn page(mut ids: Vec<OwnedUserId>, query: &str, after: Option<&UserId>) -> Option<Page> {
    let query = query.trim();
    if query.len() > 1024 || query.chars().any(char::is_control) {
        return None;
    }
    let folded = query.to_lowercase();
    ids.retain(|id| {
        after.is_none_or(|cursor| id.as_str() > cursor.as_str())
            && (folded.is_empty() || id.as_str().to_lowercase().contains(&folded))
    });
    let more = ids.len() > PAGE_SIZE;
    if more {
        // Linear selection and a small final sort even in a large room.
        ids.select_nth_unstable(PAGE_SIZE);
        ids.truncate(PAGE_SIZE);
    }
    ids.sort_unstable();
    ids.dedup();
    let next = if more { ids.last().cloned() } else { None };
    Some(Page { ids, next })
}

/// A display name is optional and never replaces the exact user ID.
pub fn label(value: Option<&str>) -> Option<&str> {
    let name = value?.trim();
    (!name.is_empty()
        && name.len() <= 512
        && !name.chars().any(|c| {
            c.is_control()
                || matches!(c,
            '\u{061c}' | '\u{200e}' | '\u{200f}' |
            '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        }))
    .then_some(name)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn users() -> Vec<OwnedUserId> {
        (0..135)
            .rev()
            .map(|n| UserId::parse(format!("@user{n:03}:example.org")).unwrap())
            .collect()
    }
    #[test]
    fn cursor_is_stable_across_removal_insert_and_filter() {
        let first = page(users(), "", None).unwrap();
        assert_eq!(first.ids.len(), 64);
        assert_eq!(
            first.next.as_deref().unwrap().as_str(),
            "@user063:example.org"
        );
        let mut changed = users();
        changed.retain(|id| Some(id) != first.next.as_ref());
        changed.push(UserId::parse("@early:example.org").unwrap());
        let next = page(changed, "", first.next.as_deref()).unwrap();
        assert_eq!(next.ids[0].as_str(), "@user064:example.org");
        let last = page(users(), "", next.next.as_deref()).unwrap();
        assert_eq!(last.ids.len(), 7);
        assert_eq!(last.next, None);
        let selected = page(users(), " USER10 ", None).unwrap();
        assert_eq!(selected.ids.len(), 10);
        assert!(page(users(), "unknown", None).unwrap().ids.is_empty());
        assert!(page(users(), &"x".repeat(1025), None).is_none());
    }
    #[test]
    fn only_a_short_unambiguous_single_line_label() {
        assert_eq!(label(Some("  Ólafur  ")), Some("Ólafur"));
        for value in ["", "Alice\n@bob:x", "name\u{202e}ID", &"long".repeat(129)] {
            assert!(label(Some(value)).is_none());
        }
    }
}
