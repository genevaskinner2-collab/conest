//! Full Matrix client (notes/MATRIX-CLIENT.md) over matrix-sdk.
//!
//! One client per process. Commands arrive as JSON through `call`, run on a
//! dedicated Tokio runtime and answer through the event queue, which a Dart
//! isolate drains with `next_event`. Nothing here blocks the caller beyond
//! queueing the command. The SDK store keeps sessions, sync position and
//! encryption keys; Dart owns only the access token copy in its vault.

mod account_plan;
mod account_store;
mod departure;
mod direct;
mod direct_pair;
mod display;
mod draft;
mod event_queue;
mod invitation;
mod notifications;
mod outbound;
mod pins;
mod preview;
mod private_room;
mod recent;
mod recent_store;
mod room_address;
mod room_alerts;
mod room_order;
mod roster;
mod sync_task;
mod typing;
mod typing_share;
mod upload;

use self::account_store::AccountStore;
use self::event_queue::{EventQueue, SessionNotice, watch_session};
use self::sync_task::SyncTask;
use std::{
    path::Path,
    sync::{LazyLock, Mutex},
    time::Duration,
};

use anyhow::{Context, Result, anyhow};
use futures_util::StreamExt;
use matrix_sdk::encryption::verification::{
    SasState, SasVerification, Verification, VerificationRequest, VerificationRequestState,
};
use matrix_sdk::ruma::events::key::verification::request::ToDeviceKeyVerificationRequestEvent;
use matrix_sdk::{
    Client, RoomState, SessionChange, SessionMeta, SessionTokens,
    attachment::AttachmentConfig,
    authentication::{
        AuthSession,
        matrix::MatrixSession,
        oauth::{
            ClientId, ClientRegistrationData, CsrfToken, OAuthSession, UserSession,
            registration::{ApplicationType, ClientMetadata, Localized, OAuthGrantType},
        },
    },
    config::SyncSettings,
    media::{MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
    reqwest::Url,
    room::MessagesOptions,
    ruma::{
        OwnedDeviceId, OwnedEventId, OwnedRoomId, OwnedUserId, TransactionId, UInt,
        api::client::{
            membership::leave_room, receipt::create_receipt::v3::ReceiptType,
            to_device::send_event_to_device::v3::Request as ToDeviceRequest, uiaa,
        },
        events::{
            ToDeviceEventType,
            receipt::ReceiptThread,
            room::{
                MediaSource,
                member::MembershipState,
                message::{MessageType, OriginalSyncRoomMessageEvent, RoomMessageEventContent},
            },
        },
        serde::Raw,
        to_device::DeviceIdOrAllDevices,
    },
    store::RoomLoadSettings,
};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use tokio::{
    runtime::Runtime,
    sync::{broadcast, oneshot},
    task::JoinHandle,
};

static RUNTIME: LazyLock<Runtime> =
    LazyLock::new(|| Runtime::new().expect("create Conest Matrix Tokio runtime"));
static CLIENT: LazyLock<Mutex<Option<Client>>> = LazyLock::new(|| Mutex::new(None));
static SYNC_TASK: SyncTask = SyncTask::new();
static SESSION_TASK: LazyLock<Mutex<Option<JoinHandle<()>>>> = LazyLock::new(|| Mutex::new(None));
type PendingOAuth = (Client, CsrfToken, LoginStore);
static PENDING_OAUTH: Mutex<Option<PendingOAuth>> = Mutex::new(None);
/// The installed session owns its exact SDK location. A later caller's
/// profile root cannot redirect logout into another account's store.
static ACTIVE_STORE: Mutex<Option<AccountStore>> = Mutex::new(None);
static EVENTS: LazyLock<EventQueue> = LazyLock::new(EventQueue::new);

/// An invocation belongs to the exact login that accepted it. A local
/// replacement may use the same Matrix user and device. The opaque tag
/// travels only over the process-local event queue, never to the server.
/// Legacy libraries/callers omit it. The serial still retires their tasks.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct ClientScope {
    tag: Option<u128>,
    serial: u64,
}

static OWNER: Mutex<ClientScope> = Mutex::new(ClientScope {
    tag: None,
    serial: 0,
});
// A verification stream can be idle forever. Wake it on retirement even
// when there is no further traffic from the previous Matrix session.
static RETIRED: LazyLock<tokio::sync::watch::Sender<()>> =
    LazyLock::new(|| tokio::sync::watch::channel(()).0);
// Keep filesystem cleanup away from the admission lock and serialize it
// with creating a fresh login store. Only runtime workers take this lock.
static STORE_EDITS: Mutex<()> = Mutex::new(());

impl ClientScope {
    fn tag(request: &Value, field: &str) -> Result<Option<u128>> {
        let Some(raw) = request.get(field) else {
            return Ok(None);
        };
        let text = raw.as_str().context("invalid Matrix session tag")?;
        if text.len() != 24 || !text.bytes().all(|c| c.is_ascii_hexdigit()) {
            return Err(anyhow!("invalid Matrix session tag"));
        }
        Ok(Some(u128::from_str_radix(text, 16)?))
    }

    fn next(self, tag: Option<u128>) -> Self {
        Self {
            tag,
            serial: self.serial.wrapping_add(1),
        }
    }

    fn transition(self, op: &str, request: &Value) -> Result<Self> {
        let tag = Self::tag(request, "clientScope")?;
        let login = matches!(op, "login_password" | "oauth_start" | "restore");
        if request["retireClient"] == true {
            if op != "stop_sync" || tag.is_none() || tag != self.tag {
                return Err(anyhow!("Matrix client already retired"));
            }
            return Ok(self.next(None));
        }
        if login && tag.is_some() {
            if tag == self.tag || Self::tag(request, "previousScope")? != self.tag {
                return Err(anyhow!("Matrix login superseded"));
            }
        } else if self.tag != tag && self.tag.is_some() {
            return Err(anyhow!("another Matrix profile owns the client"));
        } else if tag.is_some() && self.tag.is_none() && self.serial != 0 {
            // Before the first login callers can probe the library with
            // rooms. Once retired, an old queued call must never claim
            // the empty slot or interfere with the next profile's login.
            return Err(anyhow!("not signed in to Matrix"));
        }
        if login || self.tag != tag {
            Ok(self.next(tag))
        } else {
            Ok(self)
        }
    }

    fn guard(self) -> Result<std::sync::MutexGuard<'static, Self>> {
        let owner = OWNER
            .lock()
            .map_err(|_| anyhow!("Matrix owner lock poisoned"))?;
        if *owner != self {
            return Err(anyhow!("Matrix session retired"));
        }
        Ok(owner)
    }

    fn current(self) -> bool {
        self.guard().is_ok()
    }

    fn require(self) -> Result<()> {
        self.guard().map(drop)
    }

    fn watch(self, task: impl Future<Output = ()> + Send + 'static) {
        let mut retired = RETIRED.subscribe();
        if self.current() {
            RUNTIME.spawn(async move {
                tokio::select! {
                    biased;
                    _ = retired.changed() => (),
                    _ = task => (),
                }
            });
        }
    }

    fn client(self) -> Result<Client> {
        let _owner = self.guard()?;
        client()
    }

    fn pending_oauth(self) -> Result<Option<PendingOAuth>> {
        let _owner = self.guard()?;
        Ok(take_pending_oauth())
    }

    fn encode(self, mut event: Value) -> String {
        if let Some(tag) = self.tag {
            event["clientScope"] = json!(format!("{tag:024x}"));
        }
        event.to_string()
    }

    async fn emit(self, event: Value) {
        let reservation = {
            let Ok(_owner) = self.guard() else { return };
            EVENTS.reserve_notification(event["type"].as_str())
        };
        if let Some(ticket) = reservation.await {
            EVENTS.push(ticket, self.encode(event)).await;
        }
    }
}

/// Caller holds OWNER. Retiring a local profile never logs out on the
/// server and never deletes its store.
fn detach_client() {
    RETIRED.send_replace(());
    stop_sync();
    replace_task(&SESSION_TASK, None);
    if let Ok(mut client) = CLIENT.lock() {
        *client = None;
    }
    if let Ok(mut store) = ACTIVE_STORE.lock() {
        *store = None;
    }
    drop(take_pending_oauth());
}

/// Waits up to `timeout` for the next event.
pub fn next_event(timeout: Duration) -> Option<String> {
    EVENTS.pop(timeout)
}

// json! serializes embedded expressions by reference, rebuilding an entire
// Value tree. Move already parsed batches into their wire envelopes instead.
fn success_frame(request_id: &str, value: Value) -> Value {
    let mut frame = json!({"type": "result", "requestId": request_id, "ok": true});
    frame["value"] = value;
    frame
}

fn message_page(events: Vec<Value>, end: Option<&str>) -> Value {
    let mut page = json!({"events": null, "end": end});
    page["events"] = Value::Array(events);
    page
}

fn timeline_frame(
    room_id: &str,
    events: Vec<Value>,
    limited: bool,
    prev_batch: Option<&str>,
) -> Value {
    let mut frame = json!({
        "type": "timeline",
        "roomId": room_id,
        "events": null,
        "limited": limited,
        "prevBatch": prev_batch,
    });
    frame["events"] = Value::Array(events);
    frame
}

/// Queues one command. Returns at once; the outcome arrives as a `result`
/// event carrying the command's `requestId`.
pub fn call(request: Value) -> Result<()> {
    let op = request["op"]
        .as_str()
        .context("missing Matrix operation")?
        .to_owned();
    let request_id = request["requestId"].as_str().unwrap_or_default().to_owned();
    // Claim a transition before queueing work. A slow login cannot
    // attach itself after a subsequent login or profile retirement.
    let (scope, reply) = {
        let mut current = OWNER
            .lock()
            .map_err(|_| anyhow!("Matrix owner lock poisoned"))?;
        let prior = *current;
        let next = prior.transition(&op, &request)?;
        if next != prior {
            detach_client();
            *current = next;
            let retiring = request["retireClient"] == true;
            EVENTS.replace_client(retiring.then(|| {
                prior.encode(
                    json!({"type": "result", "requestId": request_id, "ok": true, "value": {}}),
                )
            }));
            if retiring {
                return Ok(());
            }
        }
        let reply = EVENTS
            .reserve_reply()
            .context("Matrix command queue is full")?;
        (next, reply)
    };
    RUNTIME.spawn(async move {
        let mut installed = None;
        let outcome = run(scope, &op, &request, &mut installed).await;
        drop(request);
        let wire = scope.encode(match outcome {
            Ok(value) => success_frame(&request_id, value),
            Err(error) => {
                installed = None;
                json!({"type": "result", "requestId": request_id, "ok": false, "error": format!("{error:#}")})
            }
        });
        if matches!(op.as_str(), "logout" | "forget" | "suspend_account") {
            EVENTS.push(reply, wire).await;
        } else {
            let published = EVENTS.reply(reply, wire, || scope.encode(json!({
                "type": "result", "requestId": request_id, "ok": false,
                "error": "Matrix session retired"
            }))).await;
            if published && let Some(ready) = installed {
                let _ = ready.send(());
            }
        }
    });
    Ok(())
}

fn client() -> Result<Client> {
    CLIENT
        .lock()
        .map_err(|_| anyhow!("Matrix client lock poisoned"))?
        .clone()
        .context("not signed in to Matrix")
}

fn text<'a>(request: &'a Value, field: &str) -> Result<&'a str> {
    request[field]
        .as_str()
        .with_context(|| format!("missing Matrix field {field}"))
}

/// Until installation only a newly created database is disposable. A
/// restore or an account switch must preserve the previous login even
/// when installation or the following vault write fails.
struct LoginStore {
    store: Option<AccountStore>,
    fresh: bool,
}

impl LoginStore {
    fn open(scope: ClientScope, request: &Value, fresh: bool) -> Result<Self> {
        let _edit = STORE_EDITS
            .lock()
            .map_err(|_| anyhow!("Matrix store closed"))?;
        scope.require()?;
        let root = Path::new(text(request, "storePath")?);
        let store = if fresh {
            AccountStore::fresh(root)?
        } else {
            AccountStore::restore(root, request["session"].get("store"))?
        };
        Ok(Self {
            store: Some(store),
            fresh,
        })
    }
}

impl Drop for LoginStore {
    fn drop(&mut self) {
        if self.fresh
            && let Some(store) = self.store.take()
        {
            // Profile replacement may drop a pending browser flow from
            // the admission thread. Never traverse the filesystem there.
            RUNTIME.spawn_blocking(move || {
                let Ok(_edit) = STORE_EDITS.lock() else {
                    return;
                };
                store.abandon();
            });
        }
    }
}

async fn build_client(request: &Value, homeserver: &str, store: &LoginStore) -> Result<Client> {
    let path = store.store.as_ref().context("missing Matrix store")?.path();
    Ok(Client::builder()
        .homeserver_url(homeserver)
        .sqlite_store(path, Some(text(request, "passphrase")?))
        .handle_refresh_tokens()
        .build()
        .await?)
}

fn session_json(client: &Client) -> Result<Value> {
    let meta = client.session_meta().context("no Matrix session")?;
    let tokens = client.session_tokens().context("no Matrix session")?;
    let mut session = json!({
        "homeserver": client.homeserver().to_string(),
        "userId": meta.user_id.to_string(),
        "deviceId": meta.device_id.to_string(),
        "accessToken": tokens.access_token,
        "refreshToken": tokens.refresh_token,
    });
    if let Ok(store) = ACTIVE_STORE.lock()
        && let Some(store) = store.as_ref()
    {
        session["store"] = json!(store.name());
    }
    // Browser sign-ins also need the registered client to refresh tokens.
    if let Some(client_id) = client.oauth().client_id().map(|id| id.as_str().to_owned()) {
        session["oauthClientId"] = json!(client_id);
    }
    Ok(session)
}

/// What the account server shows on its consent screen. A native client
/// receives the code on a loopback redirect (RFC 8252), on every platform.
fn oauth_registration(redirect_uri: &Url) -> Result<ClientRegistrationData> {
    let mut metadata = ClientMetadata::new(
        ApplicationType::Native,
        vec![OAuthGrantType::AuthorizationCode {
            redirect_uris: vec![redirect_uri.clone()],
        }],
        Localized::new(Url::parse("https://github.com/glitch-228/conest")?, []),
    );
    metadata.client_name = Some(Localized::new("Conest".to_owned(), []));
    Ok(Raw::new(&metadata)?.into())
}

fn install(
    scope: ClientScope,
    client: Client,
    mut store: LoginStore,
    changes: broadcast::Receiver<SessionChange>,
    installed: &mut Option<oneshot::Sender<()>>,
) -> Result<()> {
    let _owner = scope.guard()?;
    stop_sync();
    *ACTIVE_STORE
        .lock()
        .map_err(|_| anyhow!("Matrix store lock poisoned"))? = store.store.take();
    // Another of the user's sessions asks to verify this one. Other people
    // ask in a direct chat (below), never this way.
    client.add_event_handler(
        move |event: ToDeviceKeyVerificationRequestEvent, client: Client| async move {
            if client.user_id() != Some(&*event.sender) {
                return;
            }
            scope
                .emit(json!({
                    "type": "verification_request",
                    "userId": event.sender.to_string(),
                    "flowId": event.content.transaction_id.to_string(),
                    "fromDevice": event.content.from_device.to_string(),
                }))
                .await;
        },
    );
    // Another user asks to verify us, in a direct chat (as Element does):
    // only in a chat with just the two of us, and only while the request
    // is still open (old ones come back with history after a sign-in).
    client.add_event_handler(
        move |event: OriginalSyncRoomMessageEvent, room: matrix_sdk::Room, client: Client| async move {
            let MessageType::VerificationRequest(content) = &event.content.msgtype else {
                return;
            };
            let own = client.user_id();
            if own == Some(&*event.sender) || own != Some(&*content.to) {
                return;
            }
            if !scope.current() || !direct::pair(&room, &event.sender).await.unwrap_or(false) {
                return;
            }
            let open = client
                .encryption()
                .get_verification_request(&event.sender, event.event_id.as_str())
                .await
                .is_some_and(|request| !request.is_done() && !request.is_cancelled());
            if !open {
                return;
            }
            scope.emit(json!({
                "type": "verification_request",
                "userId": event.sender.to_string(),
                "flowId": event.event_id.to_string(),
                "fromDevice": content.from_device.to_string(),
                "roomId": room.room_id().to_string(),
            })).await;
        },
    );
    // Refreshed tokens must reach the vault copy, or a restart would restore
    // a dead token; a refused refresh means the session is gone.
    let (release, queued) = oneshot::channel();
    let watcher = client.clone();
    let task = RUNTIME.spawn(watch_session(
        changes,
        queued,
        move |change| {
            let notice = match change {
                SessionChange::TokensRefreshed => {
                    SessionNotice::Refresh(session_json(&watcher).ok()?)
                }
                SessionChange::UnknownToken(_) => SessionNotice::Revoked,
            };
            scope.current().then_some(notice)
        },
        move |notice| {
            scope.emit(match notice {
                SessionNotice::Refresh(session) => json!({"type": "session", "session": session}),
                SessionNotice::Revoked => json!({"type": "session_revoked"}),
            })
        },
    ));
    replace_task(&SESSION_TASK, Some(task));
    *CLIENT
        .lock()
        .map_err(|_| anyhow!("Matrix client lock poisoned"))? = Some(client);
    *installed = Some(release);
    Ok(())
}

fn stop_sync() {
    SYNC_TASK.stop();
}

fn replace_task(slot: &Mutex<Option<JoinHandle<()>>>, next: Option<JoinHandle<()>>) {
    if let Ok(mut task) = slot.lock() {
        if let Some(handle) = std::mem::replace(&mut *task, next) {
            handle.abort();
        }
    }
}

fn take_pending_oauth() -> Option<PendingOAuth> {
    PENDING_OAUTH.lock().ok()?.take()
}

/// Drops the installed client and deletes its store: after a sign-out, a
/// revoked session, or when the user gives up on an unreachable server.
async fn forget(scope: ClientScope, request: &Value) -> Result<()> {
    let pending = {
        let _edit = STORE_EDITS
            .lock()
            .map_err(|_| anyhow!("Matrix store closed"))?;
        let mut owner = scope.guard()?;
        *owner = scope.next(scope.tag);
        EVENTS.end_session();
        RETIRED.send_replace(());
        stop_sync();
        replace_task(&SESSION_TASK, None);
        let pending = take_pending_oauth();
        if let Ok(mut client) = CLIENT.lock() {
            *client = None;
        }
        let store = ACTIVE_STORE.lock().ok().and_then(|mut store| store.take());
        drop(owner);
        if let Some(store) = store
            && let Some(root) = request["storePath"].as_str()
        {
            let _ = store.remove(Path::new(root));
        }
        pending
    };
    if let Some((client, state, _)) = pending {
        client.oauth().abort_login(&state).await;
    }
    Ok(())
}

fn room(client: &Client, request: &Value) -> Result<matrix_sdk::Room> {
    let room_id: OwnedRoomId = text(request, "roomId")?.parse()?;
    client.get_room(&room_id).context("unknown Matrix room")
}

async fn join_address(scope: ClientScope, value: &str) -> Result<Value> {
    use room_address::Address;
    let address = Address::parse(value).context("invalid Matrix room alias or ID")?;
    let client = scope.client()?;
    let (id, servers) = match address {
        Address::Id(id) => (id, vec![]),
        Address::Alias(alias) => {
            let resolved = client.resolve_room_alias(&alias).await?;
            (resolved.room_id, resolved.servers)
        }
    };
    scope.require()?;
    // Pin the resolved room ID. A changed alias must not redirect the join.
    if !client
        .get_room(&id)
        .is_some_and(|room| room.state() == RoomState::Joined)
    {
        let via = room_address::routes(&id, servers);
        let room = client.join_room_by_id_or_alias((&*id).into(), &via).await?;
        scope.require()?;
        if room.room_id() != &*id || room.state() != RoomState::Joined {
            return Err(anyhow!("Matrix room membership not confirmed"));
        }
    }
    Ok(json!({"roomId":id.as_str()}))
}

async fn change_room_priority(scope: ClientScope, request: &Value) -> Result<Value> {
    use room_order::Priority;
    let room = room(&scope.client()?, request)?;
    if room.state() != RoomState::Joined {
        return Err(anyhow!("Matrix room is no longer joined"));
    }
    let favorite = room.is_favourite();
    let low = room.is_low_priority();
    let current = Priority::from_tags(favorite, low);
    let next = current
        .requested(request)
        .context("Matrix room priority changed")?;
    if next != current {
        scope.require()?;
        // These SDK setters leave custom tags alone and remove the opposite
        // priority. The subsequent sync is authoritative for local state.
        match next {
            Priority::Favorite => room.set_is_favourite(true, None).await?,
            Priority::Low => room.set_is_low_priority(true, None).await?,
            Priority::Normal => {
                if favorite {
                    room.set_is_favourite(false, None).await?;
                }
                if low {
                    scope.require()?;
                    room.set_is_low_priority(false, None).await?;
                }
            }
        }
        scope.require()?;
    }
    Ok(json!({}))
}

async fn leave_selected(scope: ClientScope, op: &str, request: &Value) -> Result<Value> {
    let client = scope.client()?;
    let room = room(&client, request)?;
    let declining = op == "leave";
    let action = if declining {
        // A pending decline must not remove a membership accepted elsewhere.
        if room.state() != RoomState::Invited {
            return Err(anyhow!("Matrix invitation changed"));
        }
        leave_room::v3::Request::new(room.room_id().to_owned())
    } else {
        let own = room
            .get_member_no_sync(room.own_user_id())
            .await?
            .context("Matrix membership not loaded")?;
        if room.state() != RoomState::Joined || own.membership() != &MembershipState::Join {
            return Err(anyhow!("Matrix room is no longer joined"));
        }
        let membership = own
            .event()
            .event_id()
            .context("missing Matrix membership event")?;
        let current = departure::review(
            room.room_id(),
            room.own_user_id(),
            membership,
            room.is_public(),
            room.joined_members_count(),
        );
        if op == "review_leave" {
            return Ok(current);
        }
        departure::confirmed(room.room_id(), &current, &request["review"])
            .context("Matrix room changed since confirmation")?
    };

    // Room::leave in the pinned SDK follows predecessor links recursively.
    // Send to exactly one room and let our existing sync apply the result.
    let mut changes = room.subscribe_info();
    scope.require()?;
    client.send(action).await?;
    tokio::time::timeout(Duration::from_secs(12), async {
        while !matches!(room.state(), RoomState::Left | RoomState::Banned) {
            scope.require()?;
            changes.next().await.context("Matrix room closed")?;
        }
        Ok::<(), anyhow::Error>(())
    })
    .await
    .context("Matrix leave submitted, waiting for sync")??;
    scope.require()?;
    if declining && room.state() == RoomState::Left {
        // Preserve the SDK's existing invite-decline cleanup. A previously
        // joined room, in contrast, is never forgotten on leave.
        let _ = room.forget().await;
    }
    Ok(json!({}))
}

async fn membership(room: &matrix_sdk::Room) -> Result<OwnedEventId> {
    use matrix_sdk::ruma::events::room::member::RoomMemberEventContent;
    let own = room
        .get_state_event_static_for_key::<RoomMemberEventContent, _>(room.own_user_id())
        .await?
        .context("missing Matrix membership")?
        .deserialize()?;
    anyhow::ensure!(
        room.state() == RoomState::Joined
            && own.user_id() == room.own_user_id()
            && own.membership() == &MembershipState::Join,
        "Matrix membership changed"
    );
    Ok(own
        .event_id()
        .context("missing Matrix membership event")?
        .to_owned())
}

/// Read one page from the selected account's store. This never runs
/// a full /members sync, looks up a global profile or creates a DM.
async fn room_members(scope: ClientScope, request: &Value) -> Result<Value> {
    use anyhow::ensure;
    use matrix_sdk::ruma::events::room::{
        member::RoomMemberEventContent, power_levels::UserPowerLevel,
    };
    let room = room(&scope.client()?, request)?;
    ensure!(
        text(request, "owner")? == room.own_user_id().as_str(),
        "Matrix account changed"
    );
    let binding = membership(&room).await?;
    if let Some(expected) = request.get("membership") {
        ensure!(
            expected.as_str() == Some(binding.as_str()),
            "Matrix room membership changed"
        );
    }
    let after: Option<OwnedUserId> = request
        .get("after")
        .map(|id| {
            id.as_str()
                .context("invalid Matrix cursor")?
                .parse()
                .context("invalid Matrix cursor")
        })
        .transpose()?;
    ensure!(
        after.is_none() || request.get("membership").is_some(),
        "unbound Matrix cursor"
    );
    scope.require()?;
    let ids = room.joined_user_ids().await?;
    let count = ids.len();
    let mut partial = !room.are_members_synced() || room.joined_members_count() != count as u64;
    let page = roster::page(
        ids,
        request["query"].as_str().context("missing Matrix filter")?,
        after.as_deref(),
    )
    .context("invalid Matrix filter")?;
    scope.require()?;
    let mut members = BTreeMap::new();
    let levels = room.power_levels().await.ok();
    if !page.ids.is_empty() {
        let events = room
            .get_state_events_for_keys_static::<RoomMemberEventContent, _, _>(&page.ids)
            .await?;
        for raw in events {
            let member = raw.deserialize()?;
            let id = member.user_id();
            if member.membership() != &MembershipState::Join || member.event_id().is_none() {
                continue;
            }
            ensure!(
                page.ids
                    .binary_search_by(|candidate| candidate.as_str().cmp(id.as_str()))
                    .is_ok(),
                "unexpected Matrix membership"
            );
            let power = levels.as_ref().map(|levels| levels.for_user(id));
            let level = match power {
                Some(UserPowerLevel::Int(level)) => Some(i64::from(level)),
                _ => None,
            };
            let row = json!({"userId":id, "name":roster::label(member.displayname_value()),
                "memberEvent":member.event_id(),
                "power":level, "creator":matches!(power, Some(UserPowerLevel::Infinite))});
            ensure!(
                members.insert(id.to_owned(), row).is_none(),
                "duplicate Matrix membership"
            );
        }
    }
    partial |= members.len() != page.ids.len();
    ensure!(
        membership(&room).await? == binding,
        "Matrix room membership changed"
    );
    scope.require()?;
    let invite =
        invite_room(&room) && levels.is_some_and(|p| p.user_can_invite(room.own_user_id()));
    Ok(
        json!({"owner":room.own_user_id(), "roomId":room.room_id(), "membership":binding,
        "inviteMember":u8::from(invite),"openDirect":1,
        "partial":partial, "known":count, "next":page.next, "rows":members.into_values().collect::<Vec<_>>()}),
    )
}

fn invite_room(room: &matrix_sdk::Room) -> bool {
    room.state() == RoomState::Joined
        && room.direct_targets_length() == 0
        && !room.is_space()
        && !room.encryption_state().is_unknown()
}

async fn invite_member(scope: ClientScope, send: bool, request: &Value) -> Result<Value> {
    use anyhow::ensure;
    use matrix_sdk::config::RequestConfig;
    let client = scope.client()?;
    let room = room(&client, request)?;
    let owner = room.own_user_id();
    let binding = membership(&room).await?;
    let target =
        invitation::target(request, owner, &binding).context("invalid Matrix invitation")?;
    let existing = room.get_member_no_sync(&target).await?;
    let prior = match existing.as_ref() {
        Some(member) => Some((
            member.membership(),
            member
                .event()
                .event_id()
                .context("missing Matrix membership event")?,
        )),
        None => None,
    };
    let levels = room.power_levels().await?;
    ensure!(
        membership(&room).await? == binding && invite_room(&room) && levels.user_can_invite(owner),
        "Matrix invitation unavailable"
    );
    let plan = invitation::Review {
        room: room.room_id(),
        owner,
        membership: &binding,
        target: &target,
        prior,
        encrypted: room.encryption_state().is_encrypted(),
        history: room.history_visibility_or_default(),
    };
    if !send {
        scope.require()?;
        return plan.summary().context("Matrix invitation unavailable");
    }
    let action = plan
        .confirmed(&request["review"])
        .context("Matrix invitation changed")?;
    // Room::invite_user_by_id may also transfer history keys. Send only
    // the reviewed invite, keeping the SDK's membership refresh behavior.
    let mut retired = RETIRED.subscribe();
    scope.require()?;
    let response = tokio::select! {
        biased;
        _ = retired.changed() => return Err(anyhow!("Matrix invitation retired")),
        result = client.send(action).with_request_config(RequestConfig::new().disable_retry()) => result,
    };
    room.mark_members_missing();
    response?;
    scope.require()?;
    Ok(json!({"roomId":room.room_id(),"owner":owner,"userId":target,"invited":true}))
}

async fn room_summary(room: &matrix_sdk::Room, invited: bool, read_position: bool) -> Value {
    let counts = room.unread_notification_counts();
    let mut summary = json!({
        "roomId": room.room_id().to_string(),
        "name": room.display_name().await.map(|name| name.to_string()).unwrap_or_default(),
        "direct": if invited { room.is_direct().await.unwrap_or(false) } else { direct::candidate(room) },
        "encrypted": room.encryption_state().is_encrypted(),
        "invited": invited,
        "priority": room_order::Priority::from_tags(room.is_favourite(), room.is_low_priority()).label(),
        "alias": room.canonical_alias().map(|id| id.to_string()),
        "public": room.is_public(),
        "unread": counts.notification_count,
        "highlight": counts.highlight_count,
        "members": room.joined_members_count(),
        // Who a direct chat is with, for verifying them.
        "directTargets": room
            .direct_targets()
            .into_iter()
            .map(|target| target.to_string())
            .collect::<Vec<_>>(),
    });
    if read_position && !invited && room.num_unread_messages() > 0 {
        // The subscribed event cache already reconciles implicit, private,
        // public and main-thread receipts in sync order. No per-room I/O.
        let receipts = room.read_receipts();
        room_order::read_position(
            &mut summary,
            receipts.latest_active.as_ref().map(|r| r.event_id.as_str()),
            receipts.num_unread,
        );
    }
    summary
}

fn attachment_config(request: &Value, op: &str) -> Option<AttachmentConfig> {
    use matrix_sdk::ruma::events::room::message::TextMessageEventContent;
    let (reply, captioned) = match op {
        "send_file" => (false, false),
        "send_file_reply" => (true, false),
        "send_file_caption" => (false, true),
        "send_file_caption_reply" => (true, true),
        _ => return None,
    };
    let config = match (captioned, request.get("caption")) {
        (true, Some(Value::String(body))) if !body.trim().is_empty() => {
            AttachmentConfig::new().caption(Some(TextMessageEventContent::plain(body)))
        }
        (false, None) => AttachmentConfig::new(),
        _ => return None,
    };
    if reply {
        // Keep the selected root and child. Looking up the target again after
        // the upload could change the relation or require a second request.
        let relation = outbound::reply_relation(request)?;
        return Some(config.extra_content(Some(serde_json::Map::from_iter([(
            "m.relates_to".to_owned(),
            relation,
        )]))));
    }
    if ["kind", "target", "root", "fallback"]
        .iter()
        .any(|key| request.get(*key).is_some())
    {
        return None;
    }
    Some(config)
}

async fn run(
    scope: ClientScope,
    op: &str,
    request: &Value,
    installed: &mut Option<oneshot::Sender<()>>,
) -> Result<Value> {
    scope.require()?;
    match op {
        "login_password" => {
            let store = LoginStore::open(scope, request, true)?;
            let client = build_client(request, text(request, "homeserver")?, &store).await?;
            let mut login = client
                .matrix_auth()
                .login_username(text(request, "user")?, text(request, "password")?)
                .initial_device_display_name(request["displayName"].as_str().unwrap_or("Conest"));
            if let Some(device_id) = request["deviceId"].as_str() {
                login = login.device_id(device_id);
            }
            scope.require()?;
            // The SDK starts encryption initialization before authentication
            // returns. Subscribe before that work can refresh or reject a token.
            let changes = client.subscribe_to_session_changes();
            login.send().await?;
            install(scope, client.clone(), store, changes, installed)?;
            session_json(&client)
        }
        "oauth_start" => {
            if let Some((pending, state, _)) = scope.pending_oauth()? {
                pending.oauth().abort_login(&state).await;
            }
            let store = LoginStore::open(scope, request, true)?;
            let client = build_client(request, text(request, "homeserver")?, &store).await?;
            let redirect_uri = Url::parse(text(request, "redirectUri")?)?;
            let device_id = request["deviceId"].as_str().map(OwnedDeviceId::from);
            let registration = oauth_registration(&redirect_uri)?;
            scope.require()?;
            let authorization = client
                .oauth()
                .login(redirect_uri, device_id, Some(registration), None)
                .build()
                .await?;
            let _owner = scope.guard()?;
            *PENDING_OAUTH
                .lock()
                .map_err(|_| anyhow!("Matrix sign-in lock poisoned"))? =
                Some((client, authorization.state, store));
            Ok(json!({"url": authorization.url.to_string()}))
        }
        "oauth_finish" => {
            let (client, _, store) = scope
                .pending_oauth()?
                .context("no browser sign-in in progress")?;
            let callback = Url::parse(text(request, "callbackUrl")?)?;
            let changes = client.subscribe_to_session_changes();
            client.oauth().finish_login(callback.into()).await?;
            install(scope, client.clone(), store, changes, installed)?;
            session_json(&client)
        }
        "oauth_abort" => {
            if let Some((pending, state, _)) = scope.pending_oauth()? {
                pending.oauth().abort_login(&state).await;
            }
            Ok(json!({}))
        }
        "restore" => {
            let session = &request["session"];
            let store = LoginStore::open(scope, request, false)?;
            let client = build_client(request, text(session, "homeserver")?, &store).await?;
            let user_id: OwnedUserId = text(session, "userId")?.parse()?;
            let device_id: OwnedDeviceId = text(session, "deviceId")?.into();
            let meta = SessionMeta { user_id, device_id };
            let tokens = SessionTokens {
                access_token: text(session, "accessToken")?.to_owned(),
                refresh_token: session["refreshToken"].as_str().map(str::to_owned),
            };
            let auth: AuthSession = match session["oauthClientId"].as_str() {
                Some(client_id) => OAuthSession {
                    client_id: ClientId::new(client_id.to_owned()),
                    user: UserSession { meta, tokens },
                }
                .into(),
                None => MatrixSession { meta, tokens }.into(),
            };
            scope.require()?;
            let changes = client.subscribe_to_session_changes();
            client
                .restore_session_with(auth, RoomLoadSettings::default())
                .await?;
            install(scope, client.clone(), store, changes, installed)?;
            session_json(&client)
        }
        "start_sync" => {
            let _owner = scope.guard()?;
            let client = client()?;
            let history = recent_store::subscribe(&client);
            let alerts = room_alerts::available();
            let mode = display::Mode::for_request(request);
            SYNC_TASK.start(|| RUNTIME.spawn(sync_loop(scope, client, history, alerts, mode)));
            Ok(
                json!({"messageCommands":1, "threads":1, "attachmentReplies":1, "attachmentCaptions":1, "attachmentCaptionEdits":1, "shareTyping":1, "notifications":1, "isolatedStores":1, "accounts":1, "privateRooms":1, "localDrafts":1, "directHandoffs":1,"reviewedLeave":1,"roomMembers":1,"roomPins":1,"roomAlerts":u8::from(alerts),"recentHistory":u8::from(history)}),
            )
        }
        "stop_sync" => {
            let _owner = scope.guard()?;
            stop_sync();
            Ok(json!({}))
        }
        "rooms" => {
            let client = scope.client()?;
            let read_position = request["readPosition"].as_u64() == Some(1)
                && client.event_cache().has_subscribed();
            let mut rooms = Vec::new();
            for room in client.joined_rooms() {
                rooms.push(room_summary(&room, false, read_position).await);
            }
            for room in client.invited_rooms() {
                rooms.push(room_summary(&room, true, false).await);
            }
            room_order::order(&mut rooms);
            let mut result = json!({"roomOrder":1});
            result["rooms"] = Value::Array(rooms);
            Ok(result)
        }
        "messages" => {
            let room = room(&scope.client()?, request)?;
            let mut options = MessagesOptions::backward();
            options.limit = UInt::from(request["limit"].as_u64().unwrap_or(30).min(100) as u32);
            options.from = request["from"].as_str().map(str::to_owned);
            let page = room.messages(options).await?;
            let mut events: Vec<Value> = page
                .chunk
                .iter()
                .filter_map(|event| serde_json::from_str(event.raw().json().get()).ok())
                .collect();
            display::Mode::for_request(request).apply(&mut events);
            Ok(message_page(events, page.end.as_deref()))
        }
        "send_text" => {
            let room = room(&scope.client()?, request)?;
            let sent = room
                .send(RoomMessageEventContent::text_plain(text(request, "body")?))
                .await?;
            Ok(json!({"eventId": sent.response.event_id.to_string()}))
        }
        "draft_read" | "draft_write" => draft::access(scope, op == "draft_write", request).await,
        "send_message" => {
            let room = room(&scope.client()?, request)?;
            let message = outbound::compose(request).context("invalid Matrix message")?;
            let mut send = room.send_raw(message.event_type, message.content);
            if let Some(transaction) = message.transaction {
                send = send.with_transaction_id(&transaction);
            }
            scope.require()?;
            let sent = send.await?;
            Ok(json!({"eventId": sent.response.event_id.to_string()}))
        }
        "send_raw" => {
            // Any message-like event (replies, edits, reactions); the SDK
            // encrypts it in encrypted rooms.
            let room = room(&scope.client()?, request)?;
            let sent = room
                .send_raw(text(request, "type")?, request["content"].clone())
                .await?;
            Ok(json!({"eventId": sent.response.event_id.to_string()}))
        }
        "redact" => {
            let room = room(&scope.client()?, request)?;
            let event_id: OwnedEventId = text(request, "eventId")?.parse()?;
            room.redact(&event_id, request["reason"].as_str(), None)
                .await?;
            Ok(json!({}))
        }
        "read_receipt" => {
            let room = room(&scope.client()?, request)?;
            let event_id: OwnedEventId = text(request, "eventId")?.parse()?;
            room.send_single_receipt(ReceiptType::Read, ReceiptThread::Unthreaded, event_id)
                .await?;
            Ok(json!({}))
        }
        "member" => {
            let room = room(&scope.client()?, request)?;
            let user_id: OwnedUserId = text(request, "userId")?.parse()?;
            let member = room.get_member(&user_id).await?;
            Ok(json!({
                "displayName": member.as_ref().and_then(|member| member.display_name().map(str::to_owned)),
                "avatarUrl": member.as_ref().and_then(|member| member.avatar_url().map(ToString::to_string)),
            }))
        }
        "edit_attachment_caption" => {
            let (target, edit, transaction) =
                outbound::caption_edit(request).context("invalid Matrix caption edit")?;
            let room = room(&scope.client()?, request)?;
            let joined = membership(&room).await?;
            scope.require()?;
            // The SDK resolves and decrypts the original, checks authorship
            // and builds m.replace with the existing media source and info.
            let replacement = Box::pin(room.make_edit_event(&target, edit)).await?;
            anyhow::ensure!(
                membership(&room).await? == joined,
                "Matrix membership changed"
            );
            scope.require()?;
            let sent = room
                .send(replacement)
                .with_transaction_id(transaction)
                .await?;
            Ok(json!({"eventId": sent.response.event_id.to_string()}))
        }
        "send_file" | "send_file_reply" | "send_file_caption" | "send_file_caption_reply" => {
            let config = attachment_config(request, op).context("invalid Matrix attachment")?;
            let client = scope.client()?;
            let room = room(&client, request)?;
            if room.state() != RoomState::Joined {
                return Err(anyhow!("Matrix room is no longer joined"));
            }
            // The SDK also checks this cached limit at upload, after it has
            // encrypted the whole file. Refuse oversize inputs before reading.
            let limit = client.load_or_fetch_max_upload_size().await?;
            scope.require()?;
            let path = text(request, "path")?.to_owned();
            let data =
                tokio::task::spawn_blocking(move || upload::read(Path::new(&path), limit.into()))
                    .await??;
            scope.require()?;
            if room.state() != RoomState::Joined {
                return Err(anyhow!("Matrix room is no longer joined"));
            }
            let mime: mime::Mime = request["mimeType"]
                .as_str()
                .unwrap_or("application/octet-stream")
                .parse()
                .unwrap_or(mime::APPLICATION_OCTET_STREAM);
            let response = room
                .send_attachment(text(request, "name")?, &mime, data, config)
                .await?;
            Ok(json!({"eventId": response.event_id.to_string()}))
        }
        "download" => {
            // `source` is the event content's `url`/`file` pair; encrypted
            // files are decrypted by the SDK.
            let preview = preview::Preview::from_request(request)?;
            let source: MediaSource = serde_json::from_value(request["source"].clone())?;
            let format = match (request["width"].as_u64(), request["height"].as_u64()) {
                (Some(width), Some(height)) => MediaFormat::Thumbnail(MediaThumbnailSettings::new(
                    UInt::from(width.min(2048) as u32),
                    UInt::from(height.min(2048) as u32),
                )),
                _ => MediaFormat::File,
            };
            let mut retired = RETIRED.subscribe();
            let media = scope.client()?.media();
            let parameters = MediaRequestParameters { source, format };
            let data = tokio::select! {
                biased;
                _ = retired.changed() => return Err(anyhow!("Matrix download retired")),
                result = media.get_media_content(&parameters, true) => result?,
            };
            // The SDK returns the full decrypted body. Keep larger files
            // out of the preview path, while preserving explicit saves.
            preview.verify(data.len())?;
            // Written aside and renamed, so a partial file never looks done.
            let path = text(request, "path")?;
            let partial = format!("{path}.{}.part", TransactionId::new());
            scope.require()?;
            let result: Result<()> = async {
                tokio::fs::write(&partial, &data).await?;
                scope.require()?;
                tokio::fs::rename(&partial, path).await?;
                Ok(())
            }
            .await;
            if let Err(error) = result {
                let _ = tokio::fs::remove_file(&partial).await;
                return Err(error);
            }
            Ok(json!({"bytes": data.len()}))
        }
        "send_to_device" => {
            // Plain to-device messages for the Conest carrier, which seals
            // its own payloads.
            let user_id: OwnedUserId = text(request, "userId")?.parse()?;
            let device_id: OwnedDeviceId = text(request, "deviceId")?.into();
            let content = Raw::from_json(serde_json::value::to_raw_value(&request["content"])?);
            let messages = BTreeMap::from([(
                user_id,
                BTreeMap::from([(DeviceIdOrAllDevices::DeviceId(device_id), content)]),
            )]);
            let transaction = request["transactionId"]
                .as_str()
                .map(Into::into)
                .unwrap_or_else(TransactionId::new);
            scope
                .client()?
                .send(ToDeviceRequest::new_raw(
                    ToDeviceEventType::from(text(request, "type")?),
                    transaction,
                    messages,
                ))
                .await?;
            Ok(json!({}))
        }
        "recovery_state" => {
            let client = scope.client()?;
            let encryption = client.encryption();
            let cross_signing = encryption.cross_signing_status().await;
            Ok(json!({
                "recovery": format!("{:?}", encryption.recovery().state()),
                "crossSigning": cross_signing.map(|status| status.is_complete()).unwrap_or(false),
            }))
        }
        "enable_recovery" => {
            // Creates cross-signing keys if the account has none, then secret
            // storage and key backup; the returned key is the only way to
            // read history on a new device without another signed-in one.
            let client = scope.client()?;
            let encryption = client.encryption();
            if encryption.secret_storage().is_enabled().await? {
                // A new store would replace the key the user already has.
                return Err(anyhow!(
                    "this account already has recovery set up; enter its recovery key \
                     or verify with another session"
                ));
            }
            if let Err(error) = encryption.bootstrap_cross_signing_if_needed(None).await {
                // Servers without MSC3967 ask for the password even for the
                // first cross-signing keys.
                let (Some(info), Some(password)) =
                    (error.as_uiaa_response(), request["password"].as_str())
                else {
                    return Err(match error.as_uiaa_response() {
                        Some(_) => {
                            anyhow!("M_CONEST_NEEDS_PASSWORD: the server asks for your password")
                        }
                        None => error.into(),
                    });
                };
                let user = client.user_id().context("no Matrix session")?.to_string();
                let mut auth = uiaa::Password::new(
                    uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(user)),
                    password.to_owned(),
                );
                auth.session = info.session.clone();
                encryption
                    .bootstrap_cross_signing(Some(uiaa::AuthData::Password(auth)))
                    .await?;
            }
            let complete = encryption
                .cross_signing_status()
                .await
                .is_some_and(|status| status.is_complete());
            if !complete {
                return Err(anyhow!(
                    "this session does not hold the account's signing keys; \
                     verify it with another session first"
                ));
            }
            let key = encryption.recovery().enable().await?;
            Ok(json!({"recoveryKey": key}))
        }
        "recover" => {
            scope
                .client()?
                .encryption()
                .recovery()
                .recover(text(request, "recoveryKey")?)
                .await?;
            Ok(json!({}))
        }
        "verify_own_session" => {
            // Ask another signed-in session of this account to verify us.
            let client = scope.client()?;
            let user_id = client.user_id().context("not signed in")?.to_owned();
            let identity = client
                .encryption()
                .get_user_identity(&user_id)
                .await?
                .context("set up recovery or cross-signing first")?;
            let request = identity.request_verification().await?;
            let flow_id = request.flow_id().to_owned();
            scope.watch(watch_request(scope, request));
            Ok(json!({"flowId": flow_id}))
        }
        "verify_user" => {
            // The verification request must stay in the selected private chat.
            let client = scope.client()?;
            let user_id: OwnedUserId = text(request, "userId")?.parse()?;
            let identity = match client.encryption().get_user_identity(&user_id).await? {
                Some(identity) => Some(identity),
                // Not known here yet (no encrypted chat with them so far).
                None => client.encryption().request_user_identity(&user_id).await?,
            }
            .context("this user has not set up cross-signing yet")?;
            let selected = direct::verification_room(scope, &user_id, request).await?;
            let request = identity.request_verification().await?;
            if request.room_id() != Some(selected.room_id()) {
                return Err(anyhow!("Matrix verification room changed"));
            }
            let flow_id = request.flow_id().to_owned();
            scope.watch(watch_request(scope, request));
            Ok(json!({"flowId": flow_id}))
        }
        "user_verified" => {
            let client = scope.client()?;
            let user_id: OwnedUserId = text(request, "userId")?.parse()?;
            let identity = match client.encryption().get_user_identity(&user_id).await? {
                Some(identity) => Some(identity),
                None => client.encryption().request_user_identity(&user_id).await?,
            };
            Ok(json!({
                "verified": identity.as_ref().is_some_and(|identity| identity.is_verified()),
                "crossSigning": identity.is_some(),
            }))
        }
        "verification_accept" => {
            let request = verification_request(scope, request).await?;
            direct::check_verification(scope, request.other_user_id(), request.room_id()).await?;
            request.accept().await?;
            scope.watch(watch_request(scope, request));
            Ok(json!({}))
        }
        "verification_start_sas" => {
            let request = verification_request(scope, request).await?;
            direct::check_verification(scope, request.other_user_id(), request.room_id()).await?;
            // The request's watcher follows the comparison from here.
            request
                .start_sas()
                .await?
                .context("the other session does not support emoji verification")?;
            Ok(json!({}))
        }
        "verification_confirm" | "verification_mismatch" => {
            let client = scope.client()?;
            let user_id: OwnedUserId = text(request, "userId")?.parse()?;
            let verification = client
                .encryption()
                .get_verification(&user_id, text(request, "flowId")?)
                .await
                .context("unknown verification")?;
            #[allow(irrefutable_let_patterns)]
            let Verification::SasV1(sas) = verification else {
                return Err(anyhow!("not an emoji verification"));
            };
            if op == "verification_confirm" {
                direct::check_verification(scope, sas.other_user_id(), sas.room_id()).await?;
                sas.confirm().await?;
            } else {
                sas.mismatch().await?;
            }
            Ok(json!({}))
        }
        "verification_cancel" => {
            verification_request(scope, request).await?.cancel().await?;
            Ok(json!({}))
        }
        "review_group" | "create_group" => {
            let client = scope.client()?;
            let owner = client.user_id().context("missing Matrix user")?;
            let plan =
                private_room::request(request, owner).context("invalid Matrix room details")?;
            if op == "review_group" {
                return Ok(json!({"name":plan.name, "owner":owner, "invite":plan.invite}));
            }
            scope.require()?;
            let created = client.create_room(plan).await?;
            scope.require()?;
            // The SDK may return before the next sync has seen room state.
            created.request_encryption_state().await?;
            scope.require()?;
            if created.state() != RoomState::Joined || !created.encryption_state().is_encrypted() {
                return Err(anyhow!("Matrix room encryption is not confirmed"));
            }
            Ok(json!({"roomId":created.room_id().as_str()}))
        }
        "room_priority" => change_room_priority(scope, request).await,
        "room_members" => room_members(scope, request).await,
        "room_pins" => pins::read(scope, request).await,
        "open_roster_chat" => direct::open_from_roster(scope, request).await,
        "review_invite" | "invite_member" => {
            invite_member(scope, op == "invite_member", request).await
        }
        "review_typing" | "share_typing" => {
            typing_share::access(scope, op == "share_typing", request).await
        }
        "room_alerts" | "set_room_alerts" => {
            room_alerts::access(scope, op == "set_room_alerts", request).await
        }
        "recent_history" => recent_store::load(scope, request).await,
        "clear_recent_history" => recent_store::clear(scope, request).await,
        "join_address" => join_address(scope, text(request, "address")?).await,
        "join" => {
            room(&scope.client()?, request)?.join().await?;
            Ok(json!({}))
        }
        "leave" | "review_leave" | "leave_joined" => leave_selected(scope, op, request).await,
        "create_dm" => direct::open(scope, request, false).await,
        "prepare_direct" => direct::open(scope, request, true).await,
        "send_direct" => direct::send(scope, request).await,
        "suspend_account" => {
            // Capture the SDK's latest rotation and detach in one ownership
            // turn. Do not send a server logout or remove the database.
            let mut owner = scope.guard()?;
            let active = client()?;
            let session = session_json(&active)?;
            for field in ["userId", "deviceId", "homeserver", "store"] {
                if request[field] != session[field] {
                    return Err(anyhow!("Matrix account changed"));
                }
            }
            *owner = scope.next(scope.tag);
            EVENTS.end_session();
            detach_client();
            Ok(session)
        }
        "logout" => {
            // The local session goes only once the server has revoked it;
            // otherwise the caller still holds a token it can retry with.
            scope.client()?.logout().await?;
            forget(scope, request).await?;
            Ok(json!({}))
        }
        "forget" => {
            forget(scope, request).await?;
            Ok(json!({}))
        }
        other => Err(anyhow!("unknown Matrix operation {other}")),
    }
}

async fn verification_request(scope: ClientScope, request: &Value) -> Result<VerificationRequest> {
    let user_id: OwnedUserId = text(request, "userId")?.parse()?;
    scope
        .client()?
        .encryption()
        .get_verification_request(&user_id, text(request, "flowId")?)
        .await
        .context("unknown verification request")
}

/// Reports a request's progress; when it becomes emoji verification, hands
/// over to [`watch_sas`].
async fn watch_request(scope: ClientScope, request: VerificationRequest) {
    let flow_id = request.flow_id().to_owned();
    let mut watched_starter: Option<bool> = None;
    let mut changes = request.changes();
    while let Some(state) = changes.next().await {
        if !scope.current() {
            return;
        }
        match state {
            VerificationRequestState::Ready { .. } => {
                scope
                    .emit(json!({"type": "verification", "flowId": flow_id, "state": "ready"}))
                    .await;
            }
            VerificationRequestState::Transitioned { verification } => {
                // Either side may start the comparison; when both do, the
                // SDK settles on one and can transition again, so keep
                // watching rather than stopping at the first start.
                match verification {
                    Verification::SasV1(sas) => {
                        if watched_starter.replace(sas.we_started()) != Some(sas.we_started()) {
                            scope
                                .emit(json!({
                                    "type": "verification", "flowId": flow_id, "state": "started",
                                }))
                                .await;
                            scope.watch(watch_sas(scope, flow_id.clone(), sas));
                        }
                    }
                    #[allow(unreachable_patterns)]
                    _ => {}
                }
            }
            VerificationRequestState::Done => {
                scope
                    .emit(json!({"type": "verification", "flowId": flow_id, "state": "done"}))
                    .await;
                return;
            }
            VerificationRequestState::Cancelled(info) => {
                scope
                    .emit(json!({
                        "type": "verification", "flowId": flow_id, "state": "cancelled",
                        "reason": info.reason(),
                    }))
                    .await;
                return;
            }
            _ => {}
        }
    }
}

/// Emoji verification: accepts one the other side started, then reports
/// the emojis to compare and the outcome.
async fn watch_sas(scope: ClientScope, flow_id: String, sas: SasVerification) {
    if !scope.current() {
        return;
    }
    if !sas.we_started() {
        if let Err(error) = sas.accept().await {
            scope
                .emit(json!({
                    "type": "verification", "flowId": flow_id, "state": "cancelled",
                    "reason": format!("{error:#}"),
                }))
                .await;
            return;
        }
    }
    let mut changes = sas.changes();
    while let Some(state) = changes.next().await {
        if !scope.current() {
            return;
        }
        match state {
            SasState::KeysExchanged { emojis, .. } => {
                let emojis: Vec<Value> = emojis
                    .map(|short| {
                        short
                            .emojis
                            .iter()
                            .map(|emoji| json!({"symbol": emoji.symbol, "description": emoji.description}))
                            .collect()
                    })
                    .unwrap_or_default();
                scope
                    .emit(json!({
                        "type": "verification", "flowId": flow_id, "state": "emojis",
                        "userId": sas.other_user_id().to_string(),
                        "emojis": emojis,
                    }))
                    .await;
            }
            SasState::Done { .. } => {
                scope
                    .emit(json!({"type": "verification", "flowId": flow_id, "state": "done"}))
                    .await;
                return;
            }
            SasState::Cancelled(info) => {
                // Superseded by the other side's comparison (both started
                // at once): its own watcher carries on.
                if superseded(scope, &sas, &flow_id).await {
                    return;
                }
                scope
                    .emit(json!({
                        "type": "verification", "flowId": flow_id, "state": "cancelled",
                        "reason": info.reason(),
                    }))
                    .await;
                return;
            }
            _ => {}
        }
    }
}

async fn superseded(scope: ClientScope, sas: &SasVerification, flow_id: &str) -> bool {
    let Ok(client) = scope.client() else {
        return false;
    };
    match client
        .encryption()
        .get_verification(sas.other_user_id(), flow_id)
        .await
    {
        Some(Verification::SasV1(current)) => {
            current.we_started() != sas.we_started() && !current.is_cancelled()
        }
        _ => false,
    }
}

fn room_sync_frame(rooms: &matrix_sdk::sync::RoomUpdates, mode: display::Mode) -> Value {
    let changed = rooms
        .joined
        .keys()
        .chain(rooms.invited.keys())
        .chain(rooms.left.keys())
        .map(|id| Value::String(id.to_string()))
        .collect();
    let mut frame = json!({"type": "sync"});
    frame["rooms"] = Value::Array(changed);
    // The room list refresh can coalesce a leave and a rejoin. Send
    // explicit departures with this ordered sync before the next batch.
    if mode == display::Mode::Timeline && !rooms.left.is_empty() {
        frame["leftRooms"] = Value::Array(
            rooms
                .left
                .keys()
                .map(|id| Value::String(id.to_string()))
                .collect(),
        );
    }
    frame
}

/// Keeps the store current and tells Dart which rooms changed. The SDK
/// persists the sync position itself, so a restart resumes where it was.
async fn sync_loop(
    scope: ClientScope,
    client: Client,
    history: bool,
    alerts: bool,
    mode: display::Mode,
) {
    let mut filters = room_alerts::Filters::default();
    let mut notices = notifications::Notices::default();
    let mut backoff = Duration::from_secs(2);
    while scope.current() {
        let settings = SyncSettings::default().timeout(Duration::from_secs(30));
        match client.sync_once(settings).await {
            Ok(response) => {
                backoff = Duration::from_secs(2);
                // Piggyback typing snapshots on the existing sync notice.
                // No extra queue tickets or callbacks for notification-only rooms.
                let mut typing = serde_json::Map::new();
                let watch_pins = pins::watching(scope);
                let mut pins_changed = Vec::new();
                let mut batches = Vec::new();
                // New timeline events, already decrypted where keys exist.
                for (room_id, update) in &response.rooms.joined {
                    if !update.ephemeral.is_empty()
                        && let Some(owner) = client.user_id()
                        && let Some(users) = typing::snapshot(&update.ephemeral, owner)
                    {
                        typing.insert(room_id.to_string(), users);
                    }
                    let mut notice = None;
                    let mut preference = None;
                    let mut refresh_pins =
                        watch_pins && (update.timeline.limited || pins::refreshed(&update.state));
                    let mut events = Vec::with_capacity(update.timeline.events.len());
                    for event in &update.timeline.events {
                        let Ok(raw) = serde_json::from_str(event.raw().json().get()) else {
                            continue;
                        };
                        if watch_pins && !refresh_pins {
                            refresh_pins = pins::changed(&raw, client.user_id());
                        }
                        if let Some(owner) = client.user_id()
                            && let Some(candidate) = notices.candidate(
                                owner,
                                &raw,
                                event.push_actions(),
                                update.unread_notifications.notification_count > 0,
                                update.timeline.limited,
                            )
                        {
                            if alerts {
                                let (mode, revision) = match preference {
                                    Some(value) => value,
                                    None => {
                                        let value = filters.current(&client, room_id).await;
                                        preference = Some(value);
                                        value
                                    }
                                };
                                if let Some(selected) = mode.filter(
                                    candidate,
                                    event.push_actions().unwrap_or_default(),
                                    revision,
                                ) {
                                    notice = Some(selected);
                                }
                            } else {
                                notice = Some(candidate);
                            }
                        }
                        events.push(raw);
                    }
                    if refresh_pins {
                        pins_changed.push(Value::String(room_id.to_string()));
                    }
                    if !events.is_empty() || update.timeline.limited {
                        if history && let Some(owner) = client.user_id() {
                            let batch = recent::Batch::capture(
                                owner.as_str(),
                                room_id.as_str(),
                                &events,
                                update.timeline.limited,
                            );
                            batches.push((room_id.to_owned(), batch));
                        }
                        mode.apply(&mut events);
                        let mut frame = timeline_frame(
                            room_id.as_str(),
                            events,
                            update.timeline.limited,
                            update.timeline.prev_batch.as_deref(),
                        );
                        if let Some(notice) = notice {
                            frame["notice"] = notice;
                        }
                        scope.emit(frame).await;
                    }
                }
                notices.end_initial_sync();
                // Custom to-device messages (the Conest carrier); the SDK
                // consumes its own key-sharing traffic.
                for event in &response.to_device {
                    if let Ok(value) = serde_json::from_str::<Value>(event.as_raw().json().get()) {
                        if value["type"]
                            .as_str()
                            .is_some_and(|kind| kind.starts_with("dev.conest."))
                        {
                            let mut frame = json!({"type": "to_device"});
                            frame["event"] = value;
                            scope.emit(frame).await;
                        }
                    }
                }
                let mut frame = room_sync_frame(&response.rooms, mode);
                if !pins_changed.is_empty() {
                    frame["roomPinsChanged"] = Value::Array(pins_changed);
                }
                if !typing.is_empty() {
                    frame["typing"] = Value::Object(typing);
                }
                scope.emit(frame).await;
                // Deliver live events first. Snapshot writes are optional,
                // bounded, and finish before the next sync can overtake them.
                if !batches.is_empty() {
                    recent_store::save(scope, &client, batches).await;
                }
            }
            Err(error) => {
                scope
                    .emit(json!({"type": "sync_error", "error": format!("{error:#}")}))
                    .await;
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(60));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        ClientScope, OWNER, call, message_page, next_event, success_frame, timeline_frame,
    };
    use serde_json::{Value, json};
    use std::time::Duration;

    #[test]
    fn attachment_replies_keep_only_the_selected_relation() {
        use super::{attachment_config, outbound};
        use matrix_sdk::ruma::events::room::message::{
            FileMessageEventContent, MessageType, RoomMessageEventContent,
        };
        let file = RoomMessageEventContent::new(MessageType::File(FileMessageEventContent::plain(
            "name".into(),
            "mxc://example.com/file".into(),
        )));
        let media = serde_json::to_value(file).unwrap();
        assert!(media.get("m.relates_to").is_none());
        for mut command in [
            json!({"kind":"reply","target":"$parent"}),
            json!({"kind":"thread","root":"$root","target":"$root","fallback":true}),
            json!({"kind":"thread","root":"$root","target":"$latest","fallback":true}),
            json!({"kind":"thread","root":"$root","target":"$child","fallback":false}),
        ] {
            command["body"] = json!("caption");
            command["path"] = json!("local");
            let message = outbound::compose(&command).unwrap();
            let config = attachment_config(&command, "send_file_reply").unwrap();
            assert!(config.caption.is_none());
            assert_eq!(
                Value::Object(config.extra_content.unwrap()),
                json!({"m.relates_to":message.content["m.relates_to"]})
            );
            assert!(attachment_config(&command, "send_file").is_none());
            command["caption"] = json!("First line\n<plain text> 👋");
            let captioned = attachment_config(&command, "send_file_caption_reply").unwrap();
            assert_eq!(
                serde_json::to_value(captioned.caption.unwrap()).unwrap(),
                json!({"body":command["caption"]})
            );
            assert_eq!(
                Value::Object(captioned.extra_content.unwrap()),
                json!({"m.relates_to":message.content["m.relates_to"]})
            );
            assert!(attachment_config(&command, "send_file_caption").is_none());
            assert!(attachment_config(&command, "send_file_reply").is_none());
        }
    }

    #[test]
    fn attachment_targets_never_fall_back_to_plain_uploads() {
        use super::attachment_config;
        let plain = json!({"name":"file.txt","mimeType":"text/plain"});
        assert!(
            attachment_config(&plain, "send_file")
                .unwrap()
                .extra_content
                .is_none()
        );
        assert!(attachment_config(&plain, "send_file_reply").is_none());
        for invalid in [
            json!({"target":"$a"}),
            json!({"kind":"reply"}),
            json!({"kind":"reply","target":"@someone:example.com"}),
            json!({"kind":"reply","target":"$a","fallback":false}),
            json!({"kind":"thread","target":"$a","root":"$root"}),
            json!({"kind":"thread","target":"$a","root":"!room:h","fallback":true}),
            json!({"kind":"edit","target":"$a"}),
        ] {
            assert!(attachment_config(&invalid, "send_file_reply").is_none());
            assert!(attachment_config(&invalid, "send_file").is_none());
        }
    }

    #[test]
    fn attachment_caption_is_explicit_and_never_ignored() {
        use super::attachment_config;
        let valid = json!({"caption":"Photo notes"});
        let config = attachment_config(&valid, "send_file_caption").unwrap();
        assert_eq!(config.caption.unwrap().body, "Photo notes");
        assert!(config.extra_content.is_none());
        assert!(attachment_config(&valid, "send_file_caption_reply").is_none());
        assert!(attachment_config(&valid, "send_file").is_none());
        for mut invalid in [
            json!({}),
            json!({"caption":null}),
            json!({"caption":" \n "}),
            json!({"caption":1}),
        ] {
            assert!(attachment_config(&invalid, "send_file_caption").is_none());
            invalid["kind"] = json!("reply");
            invalid["target"] = json!("$parent");
            assert!(attachment_config(&invalid, "send_file_caption_reply").is_none());
        }
    }

    #[test]
    fn sync_explicitly_retires_only_the_rooms_left_by_this_account() {
        use super::{display::Mode, room_sync_frame};
        use matrix_sdk::{ruma::room_id, sync::RoomUpdates};
        let mut rooms = RoomUpdates::default();
        rooms
            .joined
            .entry(room_id!("!joined:test").to_owned())
            .or_default();
        rooms
            .invited
            .entry(room_id!("!invited:test").to_owned())
            .or_default();
        assert!(
            room_sync_frame(&rooms, Mode::Timeline)
                .get("leftRooms")
                .is_none()
        );
        rooms
            .left
            .entry(room_id!("!former:test").to_owned())
            .or_default();
        let mut expected =
            json!({"type":"sync","rooms":["!joined:test","!invited:test","!former:test"]});
        assert_eq!(room_sync_frame(&rooms, Mode::Raw), expected);
        expected["leftRooms"] = json!(["!former:test"]);
        assert_eq!(room_sync_frame(&rooms, Mode::Timeline), expected);
    }

    #[test]
    fn timeline_batches_keep_their_storage_and_existing_wire() {
        let scope = ClientScope {
            tag: Some(0x12),
            serial: 3,
        };
        let room = "!room:example.org";
        let events = vec![
            json!({"event_id": "$2", "content": {"body": "Hello 🌍\n".repeat(8192)}}),
            json!({"event_id": "$1", "content": {"nested": [true, null, 2]}}),
        ];
        let expected = scope.encode(json!({
            "type": "timeline", "roomId": room, "events": events,
            "limited": false, "prevBatch": "prev",
        }));
        let storage = events.as_ptr();
        let body = events[0]["content"]["body"].as_str().unwrap().as_ptr();
        let frame = timeline_frame(room, events, false, Some("prev"));
        assert_eq!(frame["events"].as_array().unwrap().as_ptr(), storage);
        assert_eq!(
            frame["events"][0]["content"]["body"]
                .as_str()
                .unwrap()
                .as_ptr(),
            body
        );
        assert_eq!(scope.encode(frame), expected);
        assert_eq!(
            timeline_frame(room, vec![], true, None),
            json!({
                "type": "timeline", "roomId": room, "events": [],
                "limited": true, "prevBatch": null,
            })
        );
    }

    #[test]
    fn history_page_moves_through_the_command_reply_without_copying() {
        let scope = ClientScope::default();
        for end in [None, Some("more")] {
            let events = vec![json!({"event_id": "$2"}), json!({"event_id": "$1"})];
            let expected = scope.encode(json!({
                "type": "result", "requestId": "id", "ok": true,
                "value": {"events": events, "end": end},
            }));
            let storage = events.as_ptr();
            let page = message_page(events, end);
            assert_eq!(page["events"].as_array().unwrap().as_ptr(), storage);
            let reply = success_frame("id", page);
            assert_eq!(
                reply["value"]["events"].as_array().unwrap().as_ptr(),
                storage
            );
            assert_eq!(scope.encode(reply), expected);
        }
    }

    fn result_for(request_id: &str) -> Value {
        for _ in 0..50 {
            if let Some(event) = next_event(Duration::from_millis(100)) {
                let value: Value = serde_json::from_str(&event).unwrap();
                if value["requestId"] == request_id {
                    return value;
                }
            }
        }
        panic!("no result for {request_id}");
    }

    #[test]
    fn owner_tag_requires_an_exact_handoff() {
        let initial = ClientScope::default();
        let first = "112233445566778899aabbcc";
        let second = "112233445566778899aabbcd";
        let owner = initial
            .transition("restore", &json!({"clientScope":first}))
            .unwrap();
        for request in [
            json!({}),
            json!({"clientScope":"abc"}),
            json!({"clientScope":second}),
            json!({"clientScope":second, "previousScope":second}),
        ] {
            assert!(owner.transition("restore", &request).is_err());
        }
        let replace = json!({"clientScope":second, "previousScope":first});
        assert!(owner.transition("rooms", &replace).is_err());
        let new = owner.transition("restore", &replace).unwrap();
        assert_ne!(owner.tag, new.tag);
        assert!(new.transition("restore", &replace).is_err());
        assert!(
            new.transition(
                "stop_sync",
                &json!({"clientScope":first, "retireClient":true})
            )
            .is_err()
        );
        assert!(
            new.transition("rooms", &json!({"clientScope":second, "retireClient":true}))
                .is_err()
        );
        let legacy = initial.transition("restore", &json!({})).unwrap();
        assert_ne!(initial, legacy);
        assert_eq!(legacy.tag, None);
        let empty = new
            .transition(
                "stop_sync",
                &json!({"clientScope":second, "retireClient":true}),
            )
            .unwrap();
        for op in [
            "rooms",
            "stop_sync",
            "forget",
            "suspend_account",
            "oauth_finish",
            "send_to_device",
            "join_address",
            "room_priority",
            "room_members",
            "room_pins",
            "open_roster_chat",
            "review_invite",
            "invite_member",
            "review_typing",
            "share_typing",
            "room_alerts",
            "set_room_alerts",
            "recent_history",
            "clear_recent_history",
            "review_group",
            "create_group",
            "send_message",
            "send_file",
            "send_file_reply",
            "send_file_caption",
            "send_file_caption_reply",
            "edit_attachment_caption",
            "draft_read",
            "draft_write",
            "create_dm",
            "review_leave",
            "leave_joined",
            "prepare_direct",
            "send_direct",
        ] {
            assert!(
                empty
                    .transition(op, &json!({"clientScope":second}))
                    .is_err()
            );
        }
        assert!(empty.transition("restore", &replace).is_err());
        assert!(empty.transition("rooms", &json!({})).is_ok());
        assert!(empty.transition("restore", &json!({})).is_ok());
        for op in ["login_password", "restore", "oauth_start"] {
            assert!(
                empty
                    .transition(op, &json!({"clientScope":"111111111111111111111111"}))
                    .is_ok()
            );
        }
    }

    /// One test: the event queue is process-wide, so parallel tests would
    /// consume each other's results.
    #[test]
    fn commands_fail_through_the_event_queue_without_a_session() {
        call(json!({"op": "rooms", "requestId": "r1"})).unwrap();
        let result = result_for("r1");
        assert_eq!(result["type"], "result");
        assert_eq!(result["ok"], false);
        assert!(result["error"].as_str().unwrap().contains("not signed in"));

        call(json!({"op": "nope", "requestId": "r2"})).unwrap();
        assert_eq!(result_for("r2")["ok"], false);
        assert!(call(json!({"requestId": "r3"})).is_err());

        let first = "d1d1d1d1d1d1d1d1d1d1d1d1";
        let second = "000000000000000000000012";
        call(json!({"op":"rooms","requestId":"s1","clientScope":first})).unwrap();
        assert_eq!(result_for("s1")["clientScope"], first);
        let old = *OWNER.lock().unwrap();
        let retired = super::RETIRED.subscribe();
        // A missing session fails locally, after accepting the replacement.
        call(json!({"op":"restore","requestId":"s2","clientScope":second,"previousScope":first}))
            .unwrap();
        let result = result_for("s2");
        assert_eq!(result["clientScope"], second);
        assert_eq!(result["ok"], false);
        assert!(retired.has_changed().unwrap());
        assert!(old.require().is_err());
        super::RUNTIME.block_on(old.emit(json!({"type":"session_revoked"})));
        assert!(next_event(Duration::ZERO).is_none());
        // Even completed commands keep a slot while the reader is stalled.
        // Admission fails before dispatch; retirement never waits for space.
        for i in 0..256 {
            call(json!({"op":"rooms","requestId":format!("queued-{i}"),"clientScope":second}))
                .unwrap();
        }
        assert!(call(json!({"op":"rooms","requestId":"excess","clientScope":second})).is_err());
        assert!(call(json!({"op":"stop_sync", "retireClient":true, "clientScope":first})).is_err());
        call(
            json!({"op":"stop_sync", "retireClient":true, "clientScope":second, "requestId":"s3"}),
        )
        .unwrap();
        let retired = result_for("s3");
        assert_eq!(retired["clientScope"], second);
        assert_eq!(retired["ok"], true);
        assert!(next_event(Duration::ZERO).is_none());
        assert!(call(json!({"op":"rooms","requestId":"s4","clientScope":second})).is_err());
        assert_eq!(OWNER.lock().unwrap().tag, None);
    }
}
