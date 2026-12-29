//! Conest's room composer record. The SDK's encrypted ComposerDraft slot
//! stores the text, membership and retry ID together. Custom store values
//! are raw bytes, so they must never contain a private draft.

use super::{ClientScope, room};
use anyhow::{Context, Result, anyhow};
use matrix_sdk::{
    ComposerDraft, ComposerDraftType, RoomState, ruma::events::room::member::MembershipState,
};
use serde_json::{Value, json};

static WRITES: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
const FORMAT: &str = "conest.matrix.draft.1";

fn token(value: &Value) -> Result<&str> {
    value
        .as_str()
        .filter(|id| id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()))
        .context("invalid Matrix draft revision")
}

fn load(data: Option<ComposerDraft>, membership: &str) -> Result<Value> {
    let empty = || json!({"membership":membership});
    let Some(record) = data else {
        return Ok(empty());
    };
    if !matches!(record.draft_type, ComposerDraftType::NewMessage)
        || record.html_text.is_some()
        || !record.attachments.is_empty()
    {
        return Err(anyhow!("another composer owns this draft"));
    }
    let value: Value = serde_json::from_str(&record.plain_text)
        .map_err(|_| anyhow!("unrecognized Matrix draft"))?;
    if value["format"] != FORMAT || !value["membership"].is_string() {
        return Err(anyhow!("unrecognized Matrix draft"));
    }
    // A rejoin must never reload private text from the old membership.
    if value["membership"] != membership {
        return Ok(empty());
    }
    let revision = token(&value["revision"])?;
    let body = value["body"]
        .as_str()
        .context("missing Matrix draft text")?;
    Ok(json!({"membership":membership, "revision":revision, "body":body}))
}

/// An interrupted reply leaves two safe continuations. The exact attempted
/// revision and body already landed, or our previous base is still current.
/// A different editor, payload or membership must never become our base.
fn reconcile(previous: &Value, attempt: &Value) -> &'static str {
    if previous["membership"] != attempt["membership"] {
        return "conflict";
    }
    let Some(text) = attempt["body"].as_str() else {
        return "conflict";
    };
    let revision = &attempt["revision"];
    if (text.is_empty() && !revision.is_null()) || (!text.is_empty() && token(revision).is_err()) {
        return "conflict";
    }
    if revision == &previous["revision"] {
        return if previous["body"].as_str().unwrap_or("") == text {
            "confirmed"
        } else {
            "conflict"
        };
    }
    if previous["revision"] == attempt["expected"] {
        "retry"
    } else {
        "conflict"
    }
}

fn replacement(previous: &Value, request: &Value) -> Result<Option<ComposerDraft>> {
    if request["membership"] != previous["membership"]
        || request["expected"] != previous["revision"]
    {
        return Err(anyhow!("Matrix draft already changed"));
    }
    let text = request["body"]
        .as_str()
        .context("missing Matrix draft text")?;
    if text.is_empty() {
        return Ok(None);
    }
    let revision = token(&request["revision"])?;
    if request["revision"] == previous["revision"] && request["body"] != previous["body"] {
        return Err(anyhow!("Matrix draft identity reused"));
    }
    let data = json!({
        "format": FORMAT,
        "membership": previous["membership"],
        "revision": revision,
        "body": text,
    });
    Ok(Some(ComposerDraft {
        plain_text: data.to_string(),
        html_text: None,
        draft_type: ComposerDraftType::NewMessage,
        attachments: vec![],
    }))
}

pub(super) async fn access(scope: ClientScope, write: bool, request: &Value) -> Result<Value> {
    let _turn = WRITES.lock().await;
    let room = room(&scope.client()?, request)?;
    let me = room
        .get_member_no_sync(room.own_user_id())
        .await?
        .context("Matrix membership not loaded")?;
    if room.state() != RoomState::Joined || me.membership() != &MembershipState::Join {
        return Err(anyhow!("Matrix room is no longer joined"));
    }
    let event = me
        .event()
        .event_id()
        .context("missing Matrix membership event")?;
    let previous = load(room.load_composer_draft(None).await?, event.as_str())?;
    scope.require()?;
    if !write {
        if let Some(attempt) = request.get("reconcile") {
            return Ok(json!({"resolution":reconcile(&previous,attempt)}));
        }
        return Ok(previous);
    }
    match replacement(&previous, request)? {
        Some(record) => room.save_composer_draft(record, None).await?,
        None => room.clear_composer_draft(None).await?,
    }
    Ok(json!({}))
}

#[cfg(test)]
mod tests {
    use super::*;
    const A: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const B: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    #[test]
    fn exact_reopen_and_rejoin_isolation() {
        let current = load(None, "$join").unwrap();
        let write = json!({"membership":"$join","body":"hello\nworld","revision":A});
        let saved = replacement(&current, &write).unwrap();
        let reopened = load(saved.clone(), "$join").unwrap();
        assert_eq!(reopened["body"], "hello\nworld");
        assert_eq!(reopened["revision"], A);
        let fresh = load(saved, "$rejoin").unwrap();
        assert!(fresh["body"].is_null());
        assert!(replacement(&fresh, &write).is_err());
    }

    #[test]
    fn stale_writes_and_late_deletes_do_not_discard_newer_text() {
        let current = json!({"membership":"$join","revision":A,"body":"old"});
        let update = json!({"membership":"$join","body":"new","revision":B,"expected":A});
        let saved = replacement(&current, &update).unwrap();
        let newest = load(saved, "$join").unwrap();
        assert!(replacement(&newest, &update).is_err());
        let mut clear = json!({"membership":"$join","body":"","expected":A});
        assert!(replacement(&newest, &clear).is_err());
        clear["expected"] = json!(B);
        assert!(replacement(&newest, &clear).unwrap().is_none());
    }

    #[test]
    fn interruption_distinguishes_committed_retryable_and_conflicting_updates() {
        let base = json!({"membership":"$join","body":"old","revision":A});
        let update = json!({"membership":"$join","expected":A,"body":"new","revision":B});
        let stored = load(replacement(&base, &update).unwrap(), "$join").unwrap();
        assert_eq!(reconcile(&base, &update), "retry");
        assert_eq!(reconcile(&stored, &update), "confirmed");
        let mut other = stored.clone();
        other["body"] = json!("foreign");
        assert_eq!(reconcile(&other, &update), "conflict");
        let empty = load(None, "$join").unwrap();
        assert_eq!(reconcile(&empty, &update), "conflict");
        let clear = json!({"membership":"$join","expected":B,"body":""});
        assert_eq!(reconcile(&stored, &clear), "retry");
        assert_eq!(reconcile(&empty, &clear), "confirmed");
        assert_eq!(reconcile(&base, &clear), "conflict");
        assert_eq!(
            reconcile(&load(None, "$rejoin").unwrap(), &clear),
            "conflict"
        );
    }

    #[test]
    fn foreign_drafts_cannot_be_overwritten_or_exposed() {
        let old = ComposerDraft {
            plain_text: "unrelated".to_owned(),
            html_text: None,
            attachments: vec![],
            draft_type: ComposerDraftType::NewMessage,
        };
        assert!(load(Some(old), "$join").is_err());
        let malformed = json!({"membership":"$join","revision":"bad","body":"text"});
        assert!(replacement(&load(None, "$join").unwrap(), &malformed).is_err());
    }
}
