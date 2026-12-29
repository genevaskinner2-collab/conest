//! Matrix direct-chat routing. Normal room sends are independent. In
//! particular, refusing a Conest handoff must never trigger a send elsewhere.
use super::{ClientScope, direct_pair, membership, room, text};
use anyhow::{Context, Result, ensure};
use matrix_sdk::{
    Room, RoomMemberships, RoomState,
    ruma::{
        OwnedRoomId, OwnedUserId, RoomId, UserId,
        api::client::membership::get_member_events,
        events::{
            direct::DirectUserIdentifier,
            room::{member::MembershipState, message::RoomMessageEventContent},
        },
    },
};
use serde_json::{Value, json};
use std::time::Duration;

pub(super) fn candidate(room: &Room) -> bool {
    room.state() == RoomState::Joined
        && room.direct_targets_length() == 1
        && direct_pair::candidate(
            room.active_members_count(),
            room.join_rule(),
            room.history_visibility_or_default(),
        )
}

fn matches(room: &Room, target: &UserId) -> bool {
    candidate(room)
        && target != room.own_user_id()
        && room
            .direct_targets()
            .contains(<&DirectUserIdentifier>::from(target))
}

pub(super) async fn pair(room: &Room, target: &UserId) -> Result<bool> {
    if !matches(room, target) {
        return Ok(false);
    }
    let members = room.members(RoomMemberships::ACTIVE).await?;
    let mut pair = direct_pair::Pair::default();
    for member in members {
        if !pair.add(
            room.own_user_id(),
            target,
            member.user_id(),
            member.membership(),
        ) {
            return Ok(false);
        }
    }
    Ok(pair.complete() && matches(room, target))
}

/// An explicit shortcut from a member of one room to an existing chat.
/// This lookup cannot create a new chat, invite or pick a substitute.
pub(super) async fn open_from_roster(scope: ClientScope, request: &Value) -> Result<Value> {
    let client = scope.client()?;
    let source = room(&client, request)?;
    let owner = source.own_user_id();
    let target: OwnedUserId = text(request, "userId")?.parse()?;
    let chat_id: OwnedRoomId = text(request, "chatId")?.parse()?;
    let chat = client
        .get_room(&chat_id)
        .context("missing Matrix direct chat")?;
    let current = || {
        chat.room_id() != source.room_id()
            && matches(&chat, &target)
            && chat.encryption_state().is_encrypted()
            && source.state() == RoomState::Joined
    };
    ensure!(
        text(request, "owner")? == owner.as_str()
            && current()
            && text(request, "membership")? == membership(&source).await?.as_str(),
        "Matrix roster changed"
    );
    scope.require()?;
    ensure!(pair(&chat, &target).await?, "Matrix private chat changed");
    let selected = source
        .get_member_no_sync(&target)
        .await?
        .context("missing Matrix member")?;
    ensure!(
        selected.user_id() == target
            && selected.membership() == &MembershipState::Join
            && selected
                .event()
                .event_id()
                .is_some_and(|id| request["memberEvent"].as_str() == Some(id.as_str()))
            && text(request, "membership")? == membership(&source).await?.as_str()
            && current(),
        "Matrix member changed"
    );
    scope.require()?;
    Ok(json!({"owner":owner,"roomId":source.room_id(),"userId":target,"chatId":chat_id}))
}

pub(super) async fn open(scope: ClientScope, request: &Value, handoff: bool) -> Result<Value> {
    let target: OwnedUserId = text(request, "userId")?.parse()?;
    let client = scope.client()?;
    ensure!(
        !target.localpart().is_empty() && client.user_id() != Some(&target),
        "invalid Matrix direct recipient"
    );
    for room in client.joined_rooms() {
        if !room
            .direct_targets()
            .contains(<&DirectUserIdentifier>::from(&*target))
        {
            continue;
        }
        scope.require()?;
        if room.encryption_state().is_encrypted() && pair(&room, &target).await? {
            scope.require()?;
            return Ok(json!({"roomId":room.room_id().as_str()}));
        }
        ensure!(
            !handoff,
            "cannot confirm a private Matrix chat with this contact"
        );
    }

    scope.require()?;
    let created = client.create_dm(&target).await?;
    scope.require()?;
    // The creation response may precede the room and m.direct syncs.
    // Wait for room state changes instead of polling or inviting twice.
    let mut changes = created.subscribe_info();
    tokio::time::timeout(Duration::from_secs(12), async {
        loop {
            scope.require()?;
            if created.encryption_state().is_encrypted() && matches(&created, &target) {
                break;
            }
            changes.next().await.context("Matrix room closed")?;
        }
        Ok::<(), anyhow::Error>(())
    })
    .await
    .context("Matrix chat created, waiting for sync")??;
    ensure!(
        pair(&created, &target).await?,
        "Matrix direct chat is not ready"
    );
    scope.require()?;
    Ok(json!({"roomId":created.room_id().as_str()}))
}

pub(super) async fn send(scope: ClientScope, request: &Value) -> Result<Value> {
    let client = scope.client()?;
    let room = room(&client, request)?;
    let target: OwnedUserId = text(request, "userId")?.parse()?;
    let body = text(request, "body")?;
    ensure!(!body.trim().is_empty(), "missing Matrix text");
    let current = || matches(&room, &target) && room.encryption_state().is_encrypted();
    ensure!(
        current() && pair(&room, &target).await?,
        "Matrix direct chat changed"
    );
    // A cached /sync can lag a third participant joining or being invited.
    // Fetch the current roster for this exact room, only on explicit handoff.
    let mut members = get_member_events::v3::Request::new(room.room_id().to_owned());
    members.not_membership = Some(MembershipState::Leave);
    scope.require()?;
    let events = client.send(members).await?.chunk;
    ensure!(
        current() && direct_pair::confirmed(&events, room.room_id(), room.own_user_id(), &target),
        "Matrix direct chat membership changed"
    );
    scope.require()?;
    let sent = room.send(RoomMessageEventContent::text_plain(body)).await?;
    Ok(json!({"eventId":sent.response.event_id.as_str()}))
}

/// The SDK selects the first tagged DM on its own and may invite a user
/// who already left. Start only when that selection is the open pair.
pub(super) async fn verification_room(
    scope: ClientScope,
    target: &UserId,
    request: &Value,
) -> Result<Room> {
    let client = scope.client()?;
    let room = client
        .get_dm_room(target)
        .context("missing Matrix direct chat")?;
    if request.get("roomId").is_some() {
        ensure!(
            text(request, "roomId")? == room.room_id().as_str(),
            "Matrix direct chat changed"
        );
    }
    ensure!(
        pair(&room, target).await?,
        "Matrix direct chat membership changed"
    );
    scope.require()?;
    ensure!(
        client
            .get_dm_room(target)
            .is_some_and(|r| r.room_id() == room.room_id()),
        "Matrix direct chat changed"
    );
    Ok(room)
}

pub(super) async fn check_verification(
    scope: ClientScope,
    target: &UserId,
    room_id: Option<&RoomId>,
) -> Result<()> {
    let client = scope.client()?;
    if client.user_id() != Some(target) {
        let room = room_id
            .and_then(|id| client.get_room(id))
            .context("missing Matrix direct chat")?;
        ensure!(
            pair(&room, target).await?,
            "Matrix direct chat membership changed"
        );
    }
    scope.require()
}
