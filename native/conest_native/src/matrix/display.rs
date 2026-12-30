//! Versioned opt-in to a compact timeline over the local event queue.
//! Keep raw SDK events for notifications, pin changes and the SDK store.
//! Filter in place only after those consumers have inspected the batch.

use serde_json::{Map, Value};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Mode {
    Raw,
    Timeline,
    Recent,
}

impl Mode {
    pub(super) fn for_request(request: &Value) -> Self {
        if request["displayEvents"].as_u64() != Some(1) {
            return Self::Raw;
        }
        match request["op"].as_str() {
            Some("start_sync" | "messages") => Self::Timeline,
            Some("recent_history") => Self::Recent,
            _ => Self::Raw,
        }
    }

    pub(super) fn apply(self, events: &mut [Value]) {
        if self != Self::Raw {
            for event in events {
                if let Some(fields) = event.as_object_mut() {
                    project(fields, self == Self::Timeline);
                }
            }
        }
    }
}

fn member(field: &mut Value) -> bool {
    if let Some(fields) = field.as_object_mut() {
        fields.retain(|key, _| matches!(key.as_str(), "membership" | "displayname" | "avatar_url"));
        return true;
    }
    false
}

fn relation(field: &mut Value) -> bool {
    if let Some(fields) = field.as_object_mut() {
        fields.retain(|key, value| match key.as_str() {
            "rel_type" => {
                // Presence alone disables starting a fresh thread.
                if !value.is_string() {
                    *value = Value::Null;
                }
                true
            }
            "event_id" | "key" => value.is_string(),
            "is_falling_back" => value.is_boolean(),
            "m.in_reply_to" => {
                if let Some(reply) = value.as_object_mut() {
                    reply.retain(|key, id| key == "event_id" && id.is_string());
                    return true;
                }
                false
            }
            _ => false,
        });
        return true;
    }
    false
}

fn message(fields: &mut Map<String, Value>, live: bool, original: bool) {
    if fields.is_empty() {
        return;
    }
    fields.retain(|key, value| match key.as_str() {
        "msgtype" | "body" | "filename" => value.is_string(),
        "m.relates_to" => relation(value),
        "m.new_content" if original => {
            if let Some(edit) = value.as_object_mut() {
                message(edit, live, false);
                return true;
            }
            false
        }
        // Downloads require the complete encrypted attachment descriptor.
        // A read-only recent snapshot never uses an attachment source.
        "file" => live && value.is_object(),
        "url" => live && value.is_string(),
        "info" if live => {
            if let Some(info) = value.as_object_mut() {
                info.retain(|key, field| match key.as_str() {
                    "mimetype" => field.is_string(),
                    "size" => field.is_number(),
                    _ => false,
                });
                return !info.is_empty();
            }
            false
        }
        _ => false,
    });
    if fields.is_empty() {
        // An originally nonempty but unsupported message must not become
        // a stripped copy that redacts an earlier version of this event.
        fields.insert("msgtype".to_owned(), Value::Null);
    }
}

fn redaction(field: &mut Value) -> bool {
    if let Some(details) = field.as_object_mut() {
        details.retain(|key, _| key == "redacts");
        return true;
    }
    false
}

fn stripped_copy(field: &mut Value) -> bool {
    if let Some(reason) = field.as_object_mut() {
        reason.retain(|key, value| match key.as_str() {
            "type" | "event_id" | "sender" | "origin_server_ts" | "redacts" => true,
            "content" => redaction(value),
            _ => false,
        });
        return true;
    }
    false
}

fn project(event: &mut Map<String, Value>, live: bool) {
    let kind = event.get("type").and_then(Value::as_str);
    let membership = kind == Some("m.room.member");
    let removal = kind == Some("m.room.redaction");
    let reaction = kind == Some("m.reaction");
    let content = matches!(kind, Some("m.room.message" | "m.sticker"));
    let stripped = (content || kind == Some("m.room.encrypted"))
        && event
            .get("content")
            .and_then(Value::as_object)
            .is_some_and(Map::is_empty);
    event.retain(|key, value| match key.as_str() {
        // Even ignored event types participate in deduplication and can
        // retire pending relations. Never change identity, order or count.
        "type" | "event_id" | "sender" | "origin_server_ts" | "room_id" => true,
        "redacts" => removal,
        "state_key" => membership,
        "content" if stripped => true,
        "content" if membership => member(value),
        "content" if removal => redaction(value),
        "content" if content || reaction => {
            if let Some(fields) = value.as_object_mut() {
                if reaction {
                    fields.retain(|key, relation_value| {
                        key == "m.relates_to" && relation(relation_value)
                    });
                } else {
                    message(fields, live, true);
                }
                return true;
            }
            false
        }
        "unsigned" if membership || stripped => {
            if let Some(details) = value.as_object_mut() {
                details.retain(|key, field| {
                    (membership && key == "prev_content" && member(field))
                        || (stripped && key == "redacted_because" && stripped_copy(field))
                });
                return !details.is_empty();
            }
            false
        }
        _ => false,
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn mode(op: &str) -> Mode {
        Mode::for_request(&json!({"op":op,"displayEvents":1}))
    }

    #[test]
    fn legacy_clients_unrelated_operations_and_unknown_versions_keep_the_raw_wire() {
        let original = [json!({"type":"m.room.encrypted", "content":{"ciphertext":"keep"}})];
        for request in [
            json!({"op":"start_sync"}),
            json!({"op":"messages","displayEvents":true}),
            json!({"op":"start_sync","displayEvents":"1"}),
            json!({"op":"recent_history","displayEvents":2}),
            json!({"op":"send_raw","displayEvents":1}),
        ] {
            let mut rows = original.clone();
            Mode::for_request(&request).apply(&mut rows);
            assert_eq!(rows, original);
        }
    }

    #[test]
    fn sync_and_pages_keep_order_and_move_text_and_encrypted_media_intact() {
        let descriptor = json!({
            "url":"mxc://x/asset","key":{"k":"secret","key_ops":["decrypt"]},
            "hashes":{"sha256":"digest"},"v":"v2","iv":"iv"
        });
        let mut events = [
            json!({"type":"m.room.message","sender":"@a:x","event_id":"$1","room_id":"!a:x",
                "origin_server_ts":123,"content":{
                    "msgtype":"m.image","body":"🌍".repeat(8192),"filename":"photo.jpg",
                    "file":descriptor,"info":{"mimetype":"image/jpeg","size":12,"thumbnail_file":descriptor},
                    "formatted_body":"unused"
                },"unsigned":{"m.relations":{"m.replace":{"content":"obsolete"}}}
            }),
            json!({"type":"m.sticker","content":{"body":"Sticker","url":"mxc://x/sticker"}}),
            json!({"type":"m.room.encrypted","content":{"ciphertext":"encrypted data"}}),
            json!({"type":"m.room.name","event_id":"$4","content":{"name":"secret"}}),
        ];
        let mut page = events.clone();
        let body = events[0]["content"]["body"].as_str().unwrap().as_ptr();
        let key = events[0]["content"]["file"]["key"]["k"]
            .as_str()
            .unwrap()
            .as_ptr();
        mode("start_sync").apply(&mut events);
        mode("messages").apply(&mut page);
        assert_eq!(events, page);
        assert_eq!(
            events[0]["content"]["body"].as_str().unwrap().as_ptr(),
            body
        );
        assert_eq!(
            events[0]["content"]["file"]["key"]["k"]
                .as_str()
                .unwrap()
                .as_ptr(),
            key
        );
        assert_eq!(events[0]["content"]["file"], descriptor);
        assert_eq!(
            events[0]["content"]["info"],
            json!({"mimetype":"image/jpeg","size":12})
        );
        assert_eq!(events[0]["content"]["filename"], "photo.jpg");
        assert!(events[0]["content"].get("formatted_body").is_none());
        assert!(events[0].get("unsigned").is_none());
        assert_eq!(events[1]["content"]["url"], "mxc://x/sticker");
        assert_eq!(events[2], json!({"type":"m.room.encrypted"}));
        assert_eq!(events[3], json!({"type":"m.room.name","event_id":"$4"}));
    }

    #[test]
    fn threads_edits_quoted_replies_and_reactions_keep_only_actionable_fields() {
        let mut events = [
            json!({"type":"m.room.message","content":{
                "m.relates_to":{"rel_type":"m.thread","event_id":"$root","is_falling_back":true,
                    "m.in_reply_to":{"event_id":"$parent","extra":"unneeded"},"extra":42}
            }}),
            json!({"type":"m.room.message","content":{
                "m.relates_to":{"rel_type":"m.replace","event_id":"$edited"},
                "m.new_content":{"msgtype":"m.text","body":"replacement","formatted_body":"duplicate",
                    "m.new_content":{"body":"extra"},"m.relates_to":{"m.in_reply_to":{"event_id":"$parent"}}}
            }}),
            json!({"type":"m.reaction","content":{"m.relates_to":{"rel_type":"m.annotation",
                "event_id":"$root","key":"👍"},"irrelevant":1}}),
        ];
        mode("messages").apply(&mut events);
        assert_eq!(
            events[0]["content"]["m.relates_to"],
            json!({
                "rel_type":"m.thread","event_id":"$root","is_falling_back":true,"m.in_reply_to":{"event_id":"$parent"}
            })
        );
        assert_eq!(events[1]["content"]["m.relates_to"]["event_id"], "$edited");
        assert_eq!(
            events[1]["content"]["m.new_content"],
            json!({"msgtype":"m.text","body":"replacement",
            "m.relates_to":{"m.in_reply_to":{"event_id":"$parent"}}})
        );
        assert_eq!(
            events[2]["content"],
            json!({"m.relates_to":{"rel_type":"m.annotation",
            "event_id":"$root","key":"👍"}})
        );
    }

    #[test]
    fn a_redaction_keeps_both_targets_and_never_appears_from_an_unknown_message() {
        let reason = json!({"type":"m.room.redaction","event_id":"$reason","sender":"@a:x",
            "origin_server_ts":1,"redacts":"$original","content":{"redacts":"$other","reason":"private"}});
        for kind in ["m.room.encrypted", "m.room.message", "m.sticker"] {
            let mut events = [
                reason.clone(),
                json!({"type":kind,"content":{},"unsigned":{"redacted_because":reason,"age":1}}),
                json!({"type":kind,"content":{"unknown":true},"unsigned":{"redacted_because":reason}}),
            ];
            mode("start_sync").apply(&mut events);
            assert_eq!(events[0]["content"], json!({"redacts":"$other"}));
            assert_eq!(events[0]["redacts"], "$original");
            assert_eq!(events[1]["content"], json!({}));
            assert_eq!(events[1]["unsigned"], json!({"redacted_because":events[0]}));
            assert_ne!(events[2]["content"], json!({}));
            assert!(events[2].get("unsigned").is_none());
        }
    }

    #[test]
    fn membership_changes_keep_previous_names_and_pictures() {
        let mut events = [json!({"type":"m.room.member","state_key":"@a:x","content":{
            "membership":"join","displayname":"new","avatar_url":"mxc://x/next","reason":"personal"
        },"unsigned":{"age":2,"prev_content":{"membership":"join","displayname":"old",
            "avatar_url":"mxc://x/old","extra":"not displayed"}}})];
        mode("messages").apply(&mut events);
        assert_eq!(
            events[0],
            json!({"type":"m.room.member","state_key":"@a:x","content":{
            "membership":"join","displayname":"new","avatar_url":"mxc://x/next"
        },"unsigned":{"prev_content":{"membership":"join","displayname":"old","avatar_url":"mxc://x/old"}}})
        );
    }

    #[test]
    fn malformed_fields_keep_relation_presence_without_forwarding_unused_payloads() {
        let mut events = [json!({"type":"m.room.message","content":{
            "body":{"text":"bad"},"info":{"size":{},"mimetype":[]},
            "file":"bad","url":{"path":"bad"},
            "m.relates_to":{"rel_type":{},"event_id":42,"m.in_reply_to":{"event_id":{}}}
        }})];
        mode("messages").apply(&mut events);
        assert_eq!(
            events[0]["content"],
            json!({
                "m.relates_to":{"rel_type":null,"m.in_reply_to":{}}
            })
        );
    }

    #[test]
    fn read_only_cache_does_not_forward_download_sources_even_in_edits() {
        let mut events = [json!({"type":"m.room.message","content":{
            "msgtype":"m.file","body":"label","filename":"x","file":{"key":"private"},"info":{"size":42},
            "m.relates_to":{"rel_type":"m.replace","event_id":"$one"},
            "m.new_content":{"msgtype":"m.file","body":"new","url":"mxc://x/id","file":{"key":"private"}}
        }})];
        mode("recent_history").apply(&mut events);
        assert_eq!(
            events[0]["content"],
            json!({
                "msgtype":"m.file","body":"label","filename":"x",
                "m.relates_to":{"rel_type":"m.replace","event_id":"$one"},
                "m.new_content":{"msgtype":"m.file","body":"new"}
            })
        );
    }
}
