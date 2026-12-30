//! Room state contains references, not chat content. Return a bounded ID
//! snapshot from the synced SDK room. Dart can only resolve a target from
//! the already-loaded, decrypted timeline for this same membership.
use super::{ClientScope, membership, room, text};
use anyhow::{Result, ensure};
use matrix_sdk::{
    ruma::{EventId, OwnedEventId, UserId},
    sync::State,
};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    sync::atomic::{AtomicU64, Ordering},
};

// Until the first successful pin review, even the initial sync of a large
// account needs no extra state inspection or room IDs in the event queue.
static REVIEWED: AtomicU64 = AtomicU64::new(u64::MAX);

pub(super) fn watching(scope: ClientScope) -> bool {
    REVIEWED.load(Ordering::Acquire) == scope.serial
}

fn select(ids: &[OwnedEventId]) -> Result<Vec<&str>> {
    ensure!(ids.len() <= 1024, "Too many Matrix pins");
    let mut seen = HashSet::with_capacity(ids.len());
    let mut selected = Vec::with_capacity(ids.len());
    let mut bytes = 0;
    for event in ids {
        let id = event.as_str();
        bytes += id.len();
        ensure!(
            (2..=255).contains(&id.len())
                && !id.chars().any(|c| c.is_control() || c.is_whitespace())
                && bytes <= 65536,
            "Invalid Matrix pins"
        );
        if seen.insert(id) {
            selected.push(id);
        }
    }
    Ok(selected)
}

fn check(request: &Value, owner: &UserId, binding: &EventId) -> Result<()> {
    ensure!(
        text(request, "owner")? == owner.as_str()
            && request
                .get("membership")
                .is_none_or(|value| value.as_str() == Some(binding.as_str())),
        "Matrix room membership changed"
    );
    Ok(())
}

pub(super) async fn read(scope: ClientScope, request: &Value) -> Result<Value> {
    let room = room(&scope.client()?, request)?;
    let binding = membership(&room).await?;
    check(request, room.own_user_id(), &binding)?;
    {
        let _owner = scope.guard()?;
        REVIEWED.store(scope.serial, Ordering::Release);
    }
    let ids = room.pinned_event_ids().unwrap_or_default();
    Ok(json!({
        "owner":room.own_user_id(), "roomId":room.room_id(), "membership":binding,
        "ids":select(&ids)?
    }))
}

/// A state replacement (including sync gaps) can remove pins without a
/// corresponding event in the timeline. Don't parse entire membership
/// snapshots a second time or copy the pin list into every room summary.
pub(super) fn refreshed(state: &State) -> bool {
    match state {
        State::Before(events) | State::After(events) => !events.is_empty(),
    }
}

pub(super) fn changed(event: &Value, owner: Option<&UserId>) -> bool {
    match event["type"].as_str() {
        Some("m.room.pinned_events" | "m.room.redaction") => true,
        Some("m.room.member") => {
            owner.is_some_and(|id| event["state_key"].as_str() == Some(id.as_str()))
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::serde::Raw;

    #[test]
    fn only_event_ids_cross_the_bridge_and_duplicates_are_coalesced() {
        let ids = ["$first", "$second:test", "$first"].map(|id| id.parse().unwrap());
        assert_eq!(select(&ids).unwrap(), vec!["$first", "$second:test"]);
        assert!(select(&[]).unwrap().is_empty());
        assert!(select(&vec![ids[0].clone(); 1025]).is_err());
        let long = format!("${}", "a".repeat(252))
            .parse::<OwnedEventId>()
            .unwrap();
        assert!(select(&vec![long; 260]).is_err());
    }

    #[test]
    fn pin_reads_remain_on_one_login_and_join_event() {
        let owner = UserId::parse("@me:test").unwrap();
        let event = EventId::parse("$joined").unwrap();
        assert!(check(&json!({"owner":owner}), &owner, &event).is_ok());
        assert!(check(&json!({"owner":owner,"membership":event}), &owner, &event).is_ok());
        for request in [
            json!({"owner":"@other:test"}),
            json!({"owner":owner,"membership":null}),
            json!({"owner":owner,"membership":"$old"}),
        ] {
            assert!(check(&request, &owner, &event).is_err());
        }
    }

    #[test]
    fn state_and_redactions_refresh_but_chat_and_other_members_do_not() {
        let owner = UserId::parse("@me:test").unwrap();
        assert!(!refreshed(&State::default()));
        for state in [
            State::Before(vec![Raw::from_json_string("{}".into()).unwrap()]),
            State::After(vec![Raw::from_json_string("{}".into()).unwrap()]),
        ] {
            assert!(refreshed(&state));
        }
        for kind in ["m.room.redaction", "m.room.pinned_events"] {
            assert!(changed(&json!({"type":kind}), Some(&owner)));
        }
        assert!(changed(
            &json!({"type":"m.room.member","state_key":owner}),
            Some(&owner)
        ));
        assert!(!changed(
            &json!({"type":"m.room.member","state_key":"@other:test"}),
            Some(&owner)
        ));
        assert!(!changed(&json!({"type":"m.room.message"}), Some(&owner)));
    }
}
