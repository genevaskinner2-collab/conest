//! A sync batch may contain many receipts and several typing updates.
//! Only the latest complete typing snapshot is relevant to the room header.
use matrix_sdk::ruma::{
    UserId,
    events::{AnySyncEphemeralRoomEvent, typing::SyncTypingEvent},
    serde::Raw,
};
use serde_json::Value;

pub fn snapshot(events: &[Raw<AnySyncEphemeralRoomEvent>], owner: &UserId) -> Option<Value> {
    let event = events.iter().rev().find(|raw| {
        raw.get_field::<String>("type").ok().flatten().as_deref() == Some("m.typing")
    })?;
    let typing: SyncTypingEvent = event.deserialize_as_unchecked().ok()?;
    let mut names = Vec::new();
    for user in typing.content.user_ids {
        if user == owner || names.contains(&user) {
            continue;
        }
        names.push(user);
        // Beyond two names the header shows a group indicator.
        if names.len() == 3 {
            break;
        }
    }
    Some(Value::Array(
        names
            .into_iter()
            .map(|name| Value::String(name.to_string()))
            .collect(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn raw(data: Value) -> Raw<AnySyncEphemeralRoomEvent> {
        serde_json::from_value(data).unwrap()
    }

    #[test]
    fn typing_excludes_self_and_duplicate_ids_and_stops_at_three() {
        let own = UserId::parse("@me:x").unwrap();
        let event = raw(json!({"type":"m.typing","content":{"user_ids":[
            "@me:x", "@one:x", "@one:x", "@two:x", "@three:x", "@four:x"
        ]}}));
        assert_eq!(
            snapshot(&[event], &own),
            Some(json!(["@one:x", "@two:x", "@three:x"]))
        );
    }

    #[test]
    fn a_stop_replaces_earlier_typing_and_receipts_are_ignored() {
        let own = UserId::parse("@me:x").unwrap();
        let receipt = raw(json!({"type":"m.receipt","content":{}}));
        assert!(snapshot(std::slice::from_ref(&receipt), &own).is_none());
        let start = raw(json!({"type":"m.typing","content":{"user_ids":["@a:x"]}}));
        let stop = raw(json!({"type":"m.typing","content":{"user_ids":["@me:x"]}}));
        assert_eq!(snapshot(&[start, stop, receipt], &own), Some(json!([])));
    }
}
