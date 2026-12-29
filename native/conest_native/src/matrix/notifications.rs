//! Reduce SDK push actions to a single generic, account-local alert per
//! joined room. Never forward message bodies or sender details to the OS.
use std::collections::{HashSet, VecDeque};

use matrix_sdk::ruma::{EventId, UserId, push::Action};
use serde_json::{Value, json};

const CAPACITY: usize = 1024;

#[derive(Default)]
pub(super) struct Notices {
    seen: HashSet<String>,
    order: VecDeque<String>,
    started: bool,
}

impl Notices {
    pub fn end_initial_sync(&mut self) {
        self.started = true;
    }

    pub fn candidate(
        &mut self,
        owner: &UserId,
        event: &Value,
        actions: Option<&[Action]>,
        unread: bool,
        limited: bool,
    ) -> Option<Value> {
        let actions = actions?;
        if !actions.iter().any(|a| matches!(a, Action::Notify)) {
            return None;
        }
        let sender = event["sender"].as_str()?;
        let root = event["event_id"].as_str()?;
        let content = &event["content"];
        if sender == owner.as_str()
            || root.len() > 255
            || event.get("state_key").is_some()
            || event["unsigned"].get("redacted_because").is_some()
            || content["m.relates_to"]["rel_type"] == "m.replace"
            || content["body"].as_str()?.trim().is_empty()
            || !matches!(event["type"].as_str()?, "m.room.message" | "m.sticker")
            || EventId::parse(root).is_err()
            || UserId::parse(sender).is_err()
            || self.seen.contains(root)
        {
            return None;
        }
        if self.order.len() == CAPACITY
            && let Some(old) = self.order.pop_front()
        {
            self.seen.remove(&old);
        }
        self.seen.insert(root.to_owned());
        self.order.push_back(root.to_owned());
        // Consume catch-up and gap batches for replay suppression only.
        if !self.started || !unread || limited {
            return None;
        }
        Some(json!({
            "eventId":root,
            "silent":!actions.iter().any(|a| a.sound().is_some()),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::push::{SoundTweakValue, Tweak};

    fn event(id: &str) -> Value {
        json!({
            "event_id":id, "sender":"@other:x", "type":"m.room.message",
            "content":{"body":"private message", "msgtype":"m.text"}
        })
    }

    #[test]
    fn only_a_new_unread_notifiable_incoming_message_can_alert() {
        let owner = UserId::parse("@me:x").unwrap();
        let notify = [Action::Notify];
        let mut notices = Notices::default();
        assert!(
            notices
                .candidate(&owner, &event("$startup"), Some(&notify), true, false)
                .is_none()
        );
        notices.end_initial_sync();
        for (id, unread, limited) in [
            ("$startup", true, false),
            ("$read", false, false),
            ("$gap", true, true),
        ] {
            assert!(
                notices
                    .candidate(&owner, &event(id), Some(&notify), unread, limited)
                    .is_none()
            );
            assert!(
                notices
                    .candidate(&owner, &event(id), Some(&notify), true, false)
                    .is_none()
            );
        }
        for actions in [None, Some([].as_slice())] {
            assert!(
                notices
                    .candidate(&owner, &event("$muted"), actions, true, false)
                    .is_none()
            );
        }
        let mut invalid = event("$muted");
        invalid["sender"] = json!("@me:x");
        assert!(
            notices
                .candidate(&owner, &invalid, Some(&notify), true, false)
                .is_none()
        );
        invalid["sender"] = json!("@other:x");
        invalid["content"]["m.relates_to"] = json!({"rel_type":"m.replace"});
        assert!(
            notices
                .candidate(&owner, &invalid, Some(&notify), true, false)
                .is_none()
        );
        assert_eq!(
            notices.candidate(&owner, &event("$live"), Some(&notify), true, false),
            Some(json!({"eventId":"$live","silent":true}))
        );
        assert!(
            notices
                .candidate(&owner, &event("$live"), Some(&notify), true, false)
                .is_none()
        );
        let audible = [
            Action::Notify,
            Action::SetTweak(Tweak::Sound(SoundTweakValue::Default)),
        ];
        assert_eq!(
            notices.candidate(&owner, &event("$next"), Some(&audible), true, false),
            Some(json!({"eventId":"$next","silent":false}))
        );
    }

    #[test]
    fn bounded_replay_excludes_private_data_and_unreadable_content() {
        let owner = UserId::parse("@me:x").unwrap();
        let notify = [Action::Notify];
        let mut notices = Notices::default();
        notices.end_initial_sync();
        for kind in [
            "m.room.redaction",
            "m.room.member",
            "m.reaction",
            "m.room.encrypted",
        ] {
            let mut item = event("$x");
            item["type"] = json!(kind);
            assert!(
                notices
                    .candidate(&owner, &item, Some(&notify), true, false)
                    .is_none()
            );
        }
        for i in 0..(CAPACITY + 2) {
            assert!(
                notices
                    .candidate(&owner, &event(&format!("${i}")), Some(&notify), true, false)
                    .is_some()
            );
        }
        assert_eq!(notices.order.len(), CAPACITY);
        assert_eq!(notices.seen.len(), CAPACITY);
        assert!(!notices.seen.contains("$1"));
        assert!(notices.seen.contains("$2"));
    }
}
