//! Invite one Matrix user to the reviewed room. This request contains
//! only a Matrix ID. No third-party address, history bundle or other room.
use matrix_sdk::ruma::{
    EventId, OwnedUserId, RoomId, UserId,
    api::client::membership::invite_user::v3::{InviteUserId, Request},
    events::room::{history_visibility::HistoryVisibility, member::MembershipState},
};
use serde_json::{Value, json};

pub fn target(request: &Value, owner: &UserId, membership: &EventId) -> Option<OwnedUserId> {
    let id = request["userId"].as_str()?;
    if request["owner"].as_str()? != owner.as_str()
        || request["membership"].as_str()? != membership.as_str()
        || id == owner.as_str()
        || id.len() > 255
        || !id.bytes().all(|c| c.is_ascii_graphic())
    {
        return None;
    }
    let user: OwnedUserId = id.parse().ok()?;
    (!user.localpart().is_empty()).then_some(user)
}

pub struct Review<'a> {
    pub room: &'a RoomId,
    pub owner: &'a UserId,
    pub membership: &'a EventId,
    pub target: &'a UserId,
    pub encrypted: bool,
    pub history: HistoryVisibility,
    pub prior: Option<(&'a MembershipState, &'a EventId)>,
}

impl Review<'_> {
    pub fn summary(&self) -> Option<Value> {
        if self.owner == self.target
            || self.prior.is_some_and(|(state, _)| {
                !matches!(state, MembershipState::Leave | MembershipState::Knock)
            })
            || !matches!(
                self.history,
                HistoryVisibility::Invited
                    | HistoryVisibility::Joined
                    | HistoryVisibility::Shared
                    | HistoryVisibility::WorldReadable
            )
        {
            return None;
        }
        Some(json!({
            "roomId":self.room, "owner":self.owner, "membership":self.membership,
            "userId":self.target, "encrypted":self.encrypted, "history":self.history,
            "prior":self.prior.map(|(_,event)| event)
        }))
    }

    pub fn confirmed(&self, reviewed: &Value) -> Option<Request> {
        (self.summary()? == *reviewed).then(|| {
            Request::new(
                self.room.to_owned(),
                InviteUserId::new(self.target.to_owned()).into(),
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{event_id, room_id, user_id};

    fn plan() -> Review<'static> {
        Review {
            room: room_id!("!room:x"),
            owner: user_id!("@me:x"),
            membership: event_id!("$join"),
            target: user_id!("@a:y"),
            encrypted: true,
            history: HistoryVisibility::Shared,
            prior: None,
        }
    }

    #[test]
    fn exact_user_and_room_only_accept_current_review() {
        let p = plan();
        let data = p.summary().unwrap();
        let request = p.confirmed(&data).unwrap();
        assert_eq!(request.room_id, p.room);
        assert_eq!(
            serde_json::to_value(request.recipient).unwrap(),
            json!({"user_id":"@a:y"})
        );
        for (field, stale) in [
            ("owner", json!("@new:x")),
            ("membership", json!("$rejoined")),
            ("roomId", json!("!next:x")),
            ("userId", json!("@b:y")),
            ("encrypted", json!(false)),
            ("history", json!("world_readable")),
            ("prior", json!("$left")),
            ("unknown", json!(true)),
        ] {
            let mut changed = data.clone();
            changed[field] = stale;
            assert!(p.confirmed(&changed).is_none());
        }
    }

    #[test]
    fn reject_other_accounts_ambiguous_ids_and_existing_invites() {
        let mut p = plan();
        let mut request = p.summary().unwrap();
        assert_eq!(target(&request, p.owner, p.membership).unwrap(), p.target);
        assert!(target(&request, user_id!("@other:x"), p.membership).is_none());
        assert!(target(&request, p.owner, event_id!("$later")).is_none());
        for malformed in [
            "@me:x",
            " @a:y",
            "@:y",
            "@a:y\n",
            "@a\u{202e}:y",
            "a@y",
            "#a:y",
        ] {
            request["userId"] = json!(malformed);
            assert!(target(&request, p.owner, p.membership).is_none());
        }
        for state in [
            MembershipState::Ban,
            MembershipState::Join,
            MembershipState::Invite,
        ] {
            let active = Review {
                prior: Some((&state, event_id!("$before"))),
                ..plan()
            };
            assert!(active.summary().is_none());
        }
        p.prior = Some((&MembershipState::Knock, event_id!("$before")));
        assert_eq!(p.summary().unwrap()["prior"], "$before");
    }
}
