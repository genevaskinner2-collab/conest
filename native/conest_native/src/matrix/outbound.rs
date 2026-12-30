//! Build Matrix message-like events from composer intent. Transport,
//! encryption and server-side transaction deduplication stay with matrix-sdk.

use matrix_sdk::ruma::{OwnedEventId, OwnedTransactionId};
use serde_json::{Value, json};

pub struct Outbound {
    pub event_type: &'static str,
    pub content: Value,
    pub transaction: Option<OwnedTransactionId>,
}

/// Text and attachments must preserve the same explicit quote or thread
/// fallback. A missing or malformed target cannot become a plain send.
pub(super) fn reply_relation(command: &Value) -> Option<Value> {
    let target: OwnedEventId = command["target"].as_str()?.parse().ok()?;
    match command["kind"].as_str()? {
        "reply" if command.get("root").is_none() && command.get("fallback").is_none() => {
            Some(json!({"m.in_reply_to":{"event_id":target}}))
        }
        "thread" => {
            let root: OwnedEventId = command["root"].as_str()?.parse().ok()?;
            Some(json!({
                "rel_type":"m.thread",
                "event_id":root,
                "is_falling_back":command["fallback"].as_bool()?,
                "m.in_reply_to":{"event_id":target}
            }))
        }
        _ => None,
    }
}

pub fn compose(command: &Value) -> Option<Outbound> {
    let kind = command["kind"].as_str()?;
    if kind != "thread" && (command.get("root").is_some() || command.get("fallback").is_some()) {
        return None;
    }
    let target = || command["target"].as_str()?.parse::<OwnedEventId>().ok();
    let transaction = match command.get("transaction") {
        None => None,
        Some(value) => {
            let id = value.as_str()?;
            if id.len() != 32 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
                return None;
            }
            Some(OwnedTransactionId::from(format!("conest-{id}")))
        }
    };
    let (event_type, content) = match kind {
        "text" | "reply" | "edit" | "thread" => {
            let body = command["body"].as_str()?;
            if body.trim().is_empty() {
                return None;
            }
            let mut text = json!({"msgtype":"m.text", "body":body});
            match kind {
                "reply" | "thread" => text["m.relates_to"] = reply_relation(command)?,
                "edit" => {
                    text = json!({
                        "msgtype":"m.text",
                        "body":format!("* {body}"),
                        "m.new_content":text,
                        "m.relates_to":{"rel_type":"m.replace", "event_id":target()?}
                    });
                }
                _ if command.get("target").is_some() => return None,
                _ => {}
            }
            ("m.room.message", text)
        }
        "reaction" => {
            let key = command["key"].as_str()?;
            if key.trim().is_empty() {
                return None;
            }
            (
                "m.reaction",
                json!({
                    "m.relates_to":{"rel_type":"m.annotation", "event_id":target()?, "key":key}
                }),
            )
        }
        _ => return None,
    };
    Some(Outbound {
        event_type,
        content,
        transaction,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forms_one_event_per_intent() {
        let mut command = json!({"kind":"text","body":"hello"});
        let plain = compose(&command).unwrap();
        assert_eq!(plain.event_type, "m.room.message");
        assert_eq!(plain.content, json!({"msgtype":"m.text","body":"hello"}));
        assert!(plain.transaction.is_none());

        command["kind"] = json!("reply");
        command["target"] = json!("$message");
        let reply = compose(&command).unwrap();
        assert_eq!(
            reply.content["m.relates_to"],
            json!({"m.in_reply_to":{"event_id":"$message"}})
        );
        assert_eq!(reply.content["body"], "hello");

        command["kind"] = json!("edit");
        let edit = compose(&command).unwrap();
        assert_eq!(edit.content["m.new_content"], plain.content);
        assert_eq!(edit.content["body"], "* hello");
        assert_eq!(
            edit.content["m.relates_to"],
            json!({"rel_type":"m.replace","event_id":"$message"})
        );

        command["kind"] = json!("reaction");
        command["key"] = json!("👍");
        let reaction = compose(&command).unwrap();
        assert_eq!(reaction.event_type, "m.reaction");
        assert_eq!(
            reaction.content,
            json!({"m.relates_to":{"rel_type":"m.annotation","event_id":"$message","key":"👍"}})
        );
    }

    #[test]
    fn thread_sends_bind_the_root_and_distinguish_deliberate_quotes() {
        for (target, fallback) in [("$root", true), ("$latest", true), ("$chosen", false)] {
            let cmd = json!({"kind":"thread","target":target,"root":"$root","fallback":fallback,"body":"hi"});
            let sent = compose(&cmd).unwrap();
            assert_eq!(sent.event_type, "m.room.message");
            assert_eq!(
                sent.content,
                json!({"msgtype":"m.text","body":"hi","m.relates_to":{
                    "rel_type":"m.thread", "event_id":"$root", "is_falling_back":fallback,
                    "m.in_reply_to":{"event_id":target}
                }})
            );
        }
    }

    #[test]
    fn invalid_targets_and_malformed_retries_never_become_plain_sends() {
        for command in [
            json!({"kind":"thread","root":"$a","fallback":true,"body":"body"}),
            json!({"kind":"thread","target":"$a","root":"!room:h","fallback":true,"body":"body"}),
            json!({"kind":"thread","target":"$a","root":"$a","body":"body"}),
            json!({"kind":"reply","target":"$a","root":"$a","body":"body"}),
            json!({"kind":"edit","body":"body"}),
            json!({"kind":"reply","target":"@user:example.org","body":"body"}),
            json!({"kind":"reaction","target":"$event","key":" "}),
            json!({"kind":"text","target":"$event","body":"body"}),
            json!({"kind":"text","body":"body","transaction":"bad/id"}),
            json!({"kind":"text","body":" ","transaction":null}),
            json!({"kind":"unknown","body":"body"}),
        ] {
            assert!(compose(&command).is_none());
        }
    }

    #[test]
    fn same_transaction_reaches_the_sdk_on_retry() {
        let value =
            json!({"kind":"text","body":"hello","transaction":"0123456789abcdef0123456789abcdef"});
        let id = compose(&value).unwrap().transaction.unwrap();
        assert_eq!(id.as_str(), "conest-0123456789abcdef0123456789abcdef");
        assert_eq!(id, compose(&value).unwrap().transaction.unwrap());
    }
}
