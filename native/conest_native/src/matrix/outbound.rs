//! Build Matrix message-like events from composer intent. Transport,
//! encryption and server-side transaction deduplication stay with matrix-sdk.

use matrix_sdk::ruma::{OwnedEventId, OwnedTransactionId};
use serde_json::{Value, json};

pub struct Outbound {
    pub event_type: &'static str,
    pub content: Value,
    pub transaction: Option<OwnedTransactionId>,
}

pub fn compose(command: &Value) -> Option<Outbound> {
    let kind = command["kind"].as_str()?;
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
        "text" | "reply" | "edit" => {
            let body = command["body"].as_str()?;
            if body.trim().is_empty() {
                return None;
            }
            let mut text = json!({"msgtype":"m.text", "body":body});
            match kind {
                "reply" => {
                    text["m.relates_to"] = json!({"m.in_reply_to":{"event_id":target()?}});
                }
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
    fn invalid_targets_and_malformed_retries_never_become_plain_sends() {
        for command in [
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
