//! Device-local filters. Do not edit the homeserver's account-wide
//! push rules or remove custom rules written by other Matrix clients.
use super::{ACTIVE_STORE, ClientScope, membership, notifications::Mode, room, text};
use anyhow::{Context, Result, ensure};
use matrix_sdk::{
    Client,
    ruma::{OwnedRoomId, RoomId},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use tokio::sync::RwLock;

// Serializes review/edit against cold reads. A later write invalidates the
// sync worker's cache, including on an uncertain store acknowledgement.
static REVISION: RwLock<u64> = RwLock::const_new(0);

pub(super) fn available() -> bool {
    ACTIVE_STORE
        .lock()
        .is_ok_and(|s| s.as_ref().is_some_and(|store| store.generated()))
}

// SDK custom values need not be encrypted. Keep names and identifiers
// out of both the key and value, including in the database journal.
fn key(owner: &str, device: &str, room_id: &str) -> [u8; 32] {
    let mut stamp = Sha256::new();
    stamp.update(b"conest/matrix/room-alerts/v1");
    for id in [owner, device, room_id] {
        stamp.update((id.len() as u64).to_le_bytes());
        stamp.update(id.as_bytes());
    }
    stamp.finalize().into()
}

fn address(client: &Client, room_id: &RoomId) -> Result<[u8; 32]> {
    Ok(key(
        client.user_id().context("missing Matrix user")?.as_str(),
        client
            .device_id()
            .context("missing Matrix device")?
            .as_str(),
        room_id.as_str(),
    ))
}

async fn read(client: &Client, key: &[u8]) -> Result<Mode> {
    let raw = client.state_store().get_custom_value(key).await?;
    Mode::from_bytes(raw.as_deref()).context("invalid Matrix room alert setting")
}

/// Owned by one sync task. No work on initial catch-up, typing or
/// non-notifying events. Repeated alerts only look up a local entry.
#[derive(Default)]
pub(super) struct Filters {
    revision: u64,
    rooms: HashMap<OwnedRoomId, Mode>,
}
impl Filters {
    pub async fn current(&mut self, client: &Client, room_id: &RoomId) -> (Mode, u64) {
        let revision = REVISION.read().await;
        if self.revision != *revision {
            self.rooms.clear();
            self.revision = *revision;
        }
        if let Some(mode) = self.rooms.get(room_id) {
            return (*mode, *revision);
        }
        let Ok(key) = address(client, room_id) else {
            return (Mode::Muted, *revision);
        };
        let Ok(mode) = read(client, &key).await else {
            return (Mode::Muted, *revision);
        };
        if self.rooms.len() >= 512 {
            self.rooms.clear();
        }
        self.rooms.insert(room_id.to_owned(), mode);
        (mode, *revision)
    }
}

pub(super) async fn access(scope: ClientScope, write: bool, request: &Value) -> Result<Value> {
    let client = scope.client()?;
    let room = room(&client, request)?;
    ensure!(
        available() && text(request, "owner")? == room.own_user_id().as_str(),
        "Matrix account changed"
    );
    let mut revision = REVISION.write().await;
    let key = address(&client, room.room_id())?;
    let mut mode = read(&client, &key).await?;
    let binding = membership(&room).await?;
    if write {
        ensure!(
            request["revision"].as_u64() == Some(*revision)
                && text(request, "membership")? == binding.as_str(),
            "Matrix room alert setting changed"
        );
        mode = mode
            .edit(text(request, "expected")?, text(request, "choice")?)
            .context("invalid Matrix room alert edit")?;
        scope.require()?;
        *revision = revision.wrapping_add(1);
        let store = client.state_store();
        if mode == Mode::Matrix {
            store.remove_custom_value(&key).await?;
        } else {
            store
                .set_custom_value_no_read(&key, vec![mode as u8])
                .await?;
        }
    }
    scope.require()?;
    Ok(json!({"owner":room.own_user_id(), "roomId":room.room_id(),
        "membership":binding,"revision":*revision,"mode":mode.name()}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn local_settings_are_separate_for_each_user_device_and_room() {
        let chosen = key("@me:test", "device", "!first:test");
        assert_ne!(chosen, key("@other:test", "device", "!first:test"));
        assert_ne!(chosen, key("@me:test", "second", "!first:test"));
        assert_ne!(chosen, key("@me:test", "device", "!other:test"));
    }
}
