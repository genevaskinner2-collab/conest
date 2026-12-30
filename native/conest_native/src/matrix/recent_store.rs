use super::{
    ACTIVE_STORE, ClientScope, display, membership,
    recent::{Batch, Window},
    room, text,
};
use anyhow::{Context, Result, ensure};
use futures_util::{StreamExt, stream};
use matrix_sdk::{
    Client, Room,
    ruma::{EventId, OwnedRoomId, RoomId},
};
use serde_json::{Value, json};
use tokio::sync::RwLock;

static HISTORY: RwLock<()> = RwLock::const_new(());

/// Keep legacy roots unchanged. Only isolated, encrypted stores can
/// retain history and be removed as a unit on sign-out.
pub(super) fn subscribe(client: &Client) -> bool {
    ACTIVE_STORE
        .lock()
        .is_ok_and(|store| store.as_ref().is_some_and(|s| s.generated()))
        && client.event_cache().subscribe().is_ok()
}

fn key(id: &RoomId) -> Vec<u8> {
    format!("conest/synced/v1/{id}").into_bytes()
}

fn window<'a>(room: &'a Room, binding: &'a EventId) -> Window<'a> {
    Window {
        owner: room.own_user_id().as_str(),
        room: room.room_id().as_str(),
        membership: binding.as_str(),
    }
}

pub(super) async fn save(scope: ClientScope, client: &Client, batches: Vec<(OwnedRoomId, Batch)>) {
    stream::iter(batches)
        .for_each_concurrent(4, |(id, batch)| async move {
            let _turn = HISTORY.read().await;
            if !scope.current() {
                return;
            }
            let Some(room) = client.get_room(&id) else {
                return;
            };
            let Ok(binding) = membership(&room).await else {
                return;
            };
            let key = key(&id);
            let store = client.state_store();
            let Ok(previous) = store.get_custom_value(&key).await else {
                return;
            };
            let next =
                window(&room, &binding).merge(previous.as_deref().unwrap_or_default(), batch);
            if scope.current() {
                let _ = store.set_custom_value_no_read(&key, next).await;
            }
        })
        .await;
}

pub(super) async fn load(scope: ClientScope, request: &Value) -> Result<Value> {
    let _turn = HISTORY.read().await;
    let client = scope.client()?;
    let room = room(&client, request)?;
    ensure!(
        client.event_cache().has_subscribed()
            && text(request, "owner")? == room.own_user_id().as_str(),
        "Matrix account changed"
    );
    let binding = membership(&room).await?;
    let key = key(room.room_id());
    let saved = client
        .state_store()
        .get_custom_value(&key)
        .await?
        .unwrap_or_default();
    let mut result = json!({"owner":room.own_user_id(),"roomId":room.room_id(),"membership":binding,"events":[]});
    if !saved.is_empty() {
        scope.require()?;
        let (cache, _keep_alive) = Box::pin(room.event_cache()).await?;
        let events = Box::pin(cache.events()).await?;
        let mut rows = window(&room, &binding).read(
            &saved,
            events.iter().rev().map(|event| event.raw().json().get()),
        );
        let current = client
            .state_store()
            .get_custom_value(&key)
            .await?
            .context("Matrix cache changed")?;
        ensure!(
            saved == current && membership(&room).await? == binding,
            "Matrix membership changed"
        );
        display::Mode::for_request(request).apply(&mut rows);
        result["events"] = Value::Array(rows);
    }
    scope.require()?;
    Ok(result)
}

/// Clear only the selected account's encrypted event cache for this room.
/// The state store, drafts, media and the homeserver are independent.
pub(super) async fn clear(scope: ClientScope, request: &Value) -> Result<Value> {
    let _turn = HISTORY.write().await;
    let client = scope.client()?;
    let room = room(&client, request)?;
    ensure!(
        client.event_cache().has_subscribed()
            && text(request, "owner")? == room.own_user_id().as_str()
            && text(request, "membership")? == membership(&room).await?.as_str(),
        "Matrix account or membership changed"
    );
    scope.require()?;
    client
        .state_store()
        .remove_custom_value(&key(room.room_id()))
        .await?;
    scope.require()?;
    Box::pin(client.event_cache().forget_room(room.room_id())).await?;
    scope.require()?;
    Ok(json!({"cleared":room.room_id()}))
}
