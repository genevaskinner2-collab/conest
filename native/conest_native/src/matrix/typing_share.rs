//! Explicit, temporary typing notices for one reviewed Matrix membership.
//! The composer never passes message text. There is no background refresh.
use super::{ClientScope, RETIRED, membership, room, text};
use anyhow::{Context, Result, anyhow, ensure};
use serde_json::{Value, json};
use std::time::Duration;

// The pinned SDK refreshes after three seconds and asks the homeserver
// to expire a notice after four. Avoid crossing FFI for every keystroke.
const REFRESH_MS: u64 = 3200;

fn action(request: &Value, binding: &str) -> Result<bool> {
    ensure!(
        text(request, "membership")? == binding,
        "Matrix typing membership changed"
    );
    request["typing"]
        .as_bool()
        .context("missing Matrix typing state")
}

pub(super) async fn access(scope: ClientScope, send: bool, request: &Value) -> Result<Value> {
    let room = room(&scope.client()?, request)?;
    let owner = room.own_user_id();
    ensure!(
        text(request, "owner")? == owner.as_str(),
        "Matrix typing account changed"
    );
    if send {
        let mut retired = RETIRED.subscribe();
        scope.require()?;
        // Include membership lookup in the deadline. A stale keystroke
        // must not wait behind disk access and then trigger a fresh notice.
        let publish = async {
            let binding = membership(&room).await?;
            let active = action(request, binding.as_str())?;
            scope.require()?;
            room.typing_notice(active).await?;
            scope.require()?;
            Ok(json!({"typing":active}))
        };
        return tokio::select! {
            biased;
            _ = retired.changed() => Err(anyhow!("Matrix typing session retired")),
            result = tokio::time::timeout(Duration::from_millis(1500), publish) =>
                result.context("Matrix typing notice timed out")?,
        };
    }
    let binding = membership(&room).await?;
    scope.require()?;
    Ok(
        json!({"owner":owner,"roomId":room.room_id(),"membership":binding,"refreshAfterMs":REFRESH_MS}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_a_boolean_for_the_reviewed_membership_can_send() {
        let call = |flag| json!({"membership":"$one","typing":flag});
        for active in [true, false] {
            let command = call(json!(active));
            assert_eq!(action(&command, "$one").unwrap(), active);
            assert!(action(&command, "$other").is_err());
        }
        for invalid in [Value::Null, json!("true"), json!(1)] {
            assert!(action(&call(invalid), "$one").is_err());
        }
    }
}
