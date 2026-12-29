//! Leaving one Matrix room must never implicitly leave its predecessors.
//! The confirmation is valid only for the same membership and rejoin rules.
use matrix_sdk::ruma::{EventId, RoomId, UserId, api::client::membership::leave_room::v3::Request};
use serde_json::{Value, json};

pub fn review(
    room: &RoomId,
    owner: &UserId,
    membership: &EventId,
    public: Option<bool>,
    joined: u64,
) -> Value {
    json!({
        "roomId":room,
        "owner":owner,
        "membership":membership,
        "public":public,
        "lastMember":joined == 1,
    })
}

pub fn confirmed(room: &RoomId, current: &Value, reviewed: &Value) -> Option<Request> {
    if reviewed != current || current["roomId"].as_str()? != room.as_str() {
        return None;
    }
    Some(Request::new(room.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{event_id, room_id, user_id};

    #[test]
    fn one_review_cannot_leave_other_rooms_or_memberships() {
        let room = room_id!("!room:x");
        let current = review(room, user_id!("@me:x"), event_id!("$join"), Some(false), 1);
        assert_eq!(confirmed(room, &current, &current).unwrap().room_id, room);
        assert!(confirmed(room_id!("!predecessor:x"), &current, &current).is_none());
        for (field, stale) in [
            ("owner", json!("@old:x")),
            ("roomId", json!("!old:x")),
            ("membership", json!("$previous")),
            ("public", json!(true)),
            ("lastMember", json!(false)),
        ] {
            let mut reviewed = current.clone();
            reviewed[field] = stale;
            assert!(confirmed(room, &current, &reviewed).is_none());
        }
    }

    #[test]
    fn unknown_join_policy_is_not_public() {
        let review = review(
            room_id!("!room:x"),
            user_id!("@me:x"),
            event_id!("$join"),
            None,
            42,
        );
        assert!(review["public"].is_null());
        assert_eq!(review["lastMember"], false);
    }
}
