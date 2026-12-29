//! A room can retain its m.direct tag after new participants are invited.
//! Never use that tag alone to address text or verify a particular person.
use matrix_sdk::ruma::{
    RoomId, UserId,
    events::room::{
        history_visibility::HistoryVisibility,
        join_rules::JoinRule,
        member::{MembershipState, RoomMemberEvent},
    },
    serde::Raw,
};

/// Fast prefilter for a joined room, including invites and service members.
/// Some homeservers omit the counts. Always check actual member IDs on use.
pub fn candidate(active: u64, rule: Option<JoinRule>, history: HistoryVisibility) -> bool {
    active <= 2
        && matches!(rule, Some(JoinRule::Invite))
        && !matches!(history, HistoryVisibility::WorldReadable)
}

#[derive(Default)]
pub struct Pair {
    owner: bool,
    target: bool,
}

impl Pair {
    pub fn add(
        &mut self,
        owner: &UserId,
        target: &UserId,
        member: &UserId,
        membership: &MembershipState,
    ) -> bool {
        match membership {
            MembershipState::Join if member == owner && !self.owner => self.owner = true,
            MembershipState::Join | MembershipState::Invite
                if member == target && target != owner && !self.target =>
            {
                self.target = true
            }
            MembershipState::Leave | MembershipState::Ban | MembershipState::Knock => {}
            _ => return false,
        }
        true
    }

    pub fn complete(&self) -> bool {
        self.owner && self.target
    }
}

/// Parse the SDK's fresh /members response just before a Conest handoff.
/// Any malformed row or additional active member invalidates the response.
pub fn confirmed(
    events: &[Raw<RoomMemberEvent>],
    room: &RoomId,
    owner: &UserId,
    target: &UserId,
) -> bool {
    let mut pair = Pair::default();
    for raw in events {
        let Ok(event) = raw.deserialize() else {
            return false;
        };
        if event.room_id() != room
            || !pair.add(owner, target, event.state_key(), event.membership())
        {
            return false;
        }
    }
    pair.complete()
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{room_id, user_id};
    use serde_json::json;

    #[test]
    fn former_direct_rooms_with_public_access_or_extra_invites_do_not_qualify() {
        let eligible = |n, rule| candidate(n, rule, HistoryVisibility::Shared);
        assert!(eligible(2, Some(JoinRule::Invite)));
        assert!(!eligible(3, Some(JoinRule::Invite)));
        assert!(!eligible(2, Some(JoinRule::Public)));
        assert!(!eligible(2, Some(JoinRule::Knock)));
        assert!(!eligible(2, None));
        assert!(!candidate(
            2,
            Some(JoinRule::Invite),
            HistoryVisibility::WorldReadable
        ));
    }

    fn row(room: &str, user: &str, membership: &str) -> Raw<RoomMemberEvent> {
        serde_json::from_value(json!({
            "room_id":room, "state_key":user, "sender":"@me:x", "event_id":"$event",
            "type":"m.room.member", "origin_server_ts":123,
            "content":{"membership":membership}
        }))
        .unwrap()
    }

    fn valid(events: &[Raw<RoomMemberEvent>]) -> bool {
        confirmed(
            events,
            room_id!("!dm:x"),
            user_id!("@me:x"),
            user_id!("@them:x"),
        )
    }

    #[test]
    fn exact_pair_is_order_independent_and_retains_invited_target() {
        let owner = row("!dm:x", "@me:x", "join");
        for membership in ["join", "invite"] {
            let other = row("!dm:x", "@them:x", membership);
            assert!(valid(&[other.clone(), owner.clone()]));
            assert!(valid(&[
                owner.clone(),
                other.clone(),
                row("!dm:x", "@old:x", "leave")
            ]));
            for extra in ["join", "invite"] {
                let third = row("!dm:x", "@third:x", extra);
                assert!(!valid(&[owner.clone(), third.clone(), other.clone()]));
                assert!(!valid(&[other.clone(), owner.clone(), third]));
            }
        }
    }

    #[test]
    fn no_partial_malformed_duplicate_or_cross_room_proof() {
        let owner = row("!dm:x", "@me:x", "join");
        let target = row("!dm:x", "@them:x", "join");
        for invalid in [
            vec![owner.clone()],
            vec![owner.clone(), row("!dm:x", "@them:x", "leave")],
            vec![owner.clone(), row("!dm:x", "@other:x", "join")],
            vec![owner.clone(), row("!else:x", "@them:x", "join")],
            vec![row("!dm:x", "@me:x", "invite"), target.clone()],
            vec![owner.clone(), target.clone(), target.clone()],
            vec![owner, target, serde_json::from_value(json!({})).unwrap()],
        ] {
            assert!(!valid(&invalid));
        }
    }
}
