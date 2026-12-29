//! Prepare and revalidate an explicit invitation list for a private room.
//! The caller cannot select a public preset or omit the encryption event.

use matrix_sdk::ruma::{
    OwnedUserId, UserId,
    api::client::room::{
        Visibility,
        create_room::v3::{Request, RoomPreset},
    },
    events::{InitialStateEvent, room::encryption::RoomEncryptionEventContent},
};
use serde_json::Value;
use std::collections::HashSet;

pub fn request(data: &Value, owner: &UserId) -> Option<Request> {
    if data["owner"].as_str()? != owner.as_str() {
        return None;
    }
    let name = data["name"].as_str()?.trim();
    if name.is_empty() || name.len() > 255 || name.chars().any(char::is_control) {
        return None;
    }
    let people = data["invite"].as_array()?;
    let mut seen = HashSet::new();
    let mut request = Request::new();
    for person in people {
        let id = person.as_str()?.trim();
        if id.len() > 255 || !seen.insert(id) || id == owner.as_str() {
            return None;
        }
        let user: OwnedUserId = id.parse().ok()?;
        if user.localpart().is_empty() {
            return None;
        }
        request.invite.push(user);
    }
    request.name = Some(name.to_owned());
    request.preset = Some(RoomPreset::PrivateChat);
    request.visibility = Visibility::Private;
    request.initial_state.push(
        InitialStateEvent::with_empty_state_key(
            RoomEncryptionEventContent::with_recommended_defaults(),
        )
        .to_raw_any(),
    );
    Some(request)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn private_creation_is_not_a_direct_room_and_requires_encryption() {
        let owner = UserId::parse("@me:example.org").unwrap();
        let data = json!({
            "name":" Project ", "owner":owner,
            "invite":["@j:example.org", "@k:example.net"],
            "visibility":"public", "initial_state":[], "is_direct":true
        });
        let result = request(&data, &owner).unwrap();
        assert_eq!(result.preset, Some(RoomPreset::PrivateChat));
        assert_eq!(result.visibility, Visibility::Private);
        assert!(!result.is_direct);
        assert_eq!(result.name.as_deref(), Some("Project"));
        assert_eq!(result.invite.len(), 2);
        assert_eq!(result.invite[1].as_str(), "@k:example.net");
        assert_eq!(result.initial_state.len(), 1);
        let encryption: Value = result.initial_state[0].deserialize_as_unchecked().unwrap();
        assert_eq!(encryption["type"], "m.room.encryption");
        assert_eq!(encryption["state_key"], "");
        assert_eq!(encryption["content"]["algorithm"], "m.megolm.v1.aes-sha2");
    }

    #[test]
    fn malformed_or_ambiguous_invites_do_not_create_partial_groups() {
        let owner = UserId::parse("@me:example.org").unwrap();
        let mut data = json!({"name":"Room", "owner":owner, "invite":[]});
        for invalid in [
            json!(["missing-server"]),
            json!(["@:x"]),
            json!([" @me:example.org "]),
            json!(["@one:x", " @one:x "]),
            json!(["@one:x", "#room:x"]),
            json!(["@one:x", null]),
        ] {
            data["invite"] = invalid;
            assert!(request(&data, &owner).is_none());
        }
        data["invite"] = json!(["@one:x"]);
        data["owner"] = json!("@former:example.org");
        assert!(request(&data, &owner).is_none());
        data["owner"] = json!(owner);
        data["name"] = json!("\n");
        assert!(request(&data, &owner).is_none());
    }
}
