//! Order summaries once before a room refresh crosses the bridge.
use serde_json::Value;
use std::cmp::Reverse;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Priority {
    Favorite,
    Normal,
    Low,
}

impl Priority {
    pub fn from_tags(favorite: bool, low: bool) -> Self {
        match (favorite, low) {
            (true, _) => Self::Favorite,
            (_, true) => Self::Low,
            _ => Self::Normal,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Favorite => "favorite",
            Self::Normal => "normal",
            Self::Low => "low",
        }
    }

    pub fn requested(self, command: &Value) -> Option<Self> {
        if command["expected"].as_str()? != self.label() {
            return None;
        }
        match command["priority"].as_str()? {
            "favorite" => Some(Self::Favorite),
            "normal" => Some(Self::Normal),
            "low" => Some(Self::Low),
            _ => None,
        }
    }
}

pub fn order(rows: &mut [Value]) {
    // Preserve the SDK's relative order on ties. Do not copy names or IDs.
    rows.sort_by_cached_key(|row| {
        let rank = if row["invited"] == true {
            3
        } else {
            match row["priority"].as_str() {
                Some("favorite") => 0,
                Some("low") => 2,
                _ => 1,
            }
        };
        (rank, Reverse(row["unread"].as_u64().unwrap_or_default()))
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn priorities_then_unread_with_invitations_last() {
        let mut rows = vec![
            json!({"id":"invite","invited":true,"priority":"favorite","unread":99}),
            json!({"id":"low","priority":"low","unread":42}),
            json!({"id":"first","priority":"normal","unread":0}),
            json!({"id":"favorite","priority":"favorite","unread":0}),
            json!({"id":"next","priority":"normal","unread":0}),
            json!({"id":"new","priority":"normal","unread":1}),
        ];
        order(&mut rows);
        assert_eq!(
            rows.iter()
                .map(|r| r["id"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["favorite", "new", "first", "next", "low", "invite"]
        );
    }

    #[test]
    fn reject_unknown_and_stale_changes() {
        let favorite = Priority::from_tags(true, false);
        assert_eq!(favorite, Priority::Favorite);
        assert_eq!(Priority::from_tags(false, true), Priority::Low);
        assert_eq!(Priority::from_tags(false, false), Priority::Normal);
        let change = json!({"expected":"favorite", "priority":"low"});
        assert_eq!(favorite.requested(&change), Some(Priority::Low));
        assert_eq!(Priority::Normal.requested(&change), None);
        assert_eq!(
            favorite.requested(&json!({"expected":"favorite","priority":"work"})),
            None
        );
    }
}
