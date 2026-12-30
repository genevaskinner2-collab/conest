//! Tor carrier (M20) over Arti: one onion service per device, reached by
//! contacts over Tor, optionally through bridges and pluggable transports.
//!
//! Same shape as `matrix.rs`: commands arrive as JSON through `call`, run
//! on a dedicated Tokio runtime and answer through an event queue that a
//! Dart isolate drains with `next_event`.
//!
//! Wire format between onion services: a stream carries frames, each a
//! 4-byte big-endian length then the bytes (at most [`MAX_FRAME`]). The
//! frames are Conest carrier frames, already sealed per contact.
//!
//! Anyone who learns the onion address can connect, so everything a
//! stranger can cause is bounded: concurrent streams, streams per circuit,
//! introductions, idle time, memory per frame and the bytes waiting in the
//! event queue.

use std::{
    collections::{HashMap, VecDeque},
    future::Future,
    panic::AssertUnwindSafe,
    sync::{
        Arc, Condvar, LazyLock, Mutex, Once,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use arti_client::{
    DataStream, TorClient,
    config::{
        BridgeConfigBuilder, CfgPath, TorClientConfigBuilder,
        onion_service::OnionServiceConfigBuilder, pt::TransportConfigBuilder,
    },
};
use base64::Engine;
use futures_util::{
    FutureExt, StreamExt,
    future::{Either, select},
};
use safelog::DisplayRedacted;
use serde_json::{Value, json};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    runtime::Runtime,
    sync::{Mutex as AsyncMutex, Notify},
    task::{AbortHandle, JoinSet},
    time::timeout,
};
use tor_cell::relaycell::msg::Connected;
use tor_hsservice::{
    RendRequest, RunningOnionService, config::TokenBucketConfig, handle_rend_requests,
    status::State,
};
use tor_proto::stream::IncomingStreamRequest;
use tor_rtcompat::PreferredRuntime;

#[path = "tor_proxy.rs"]
mod proxy;

/// The virtual port of Conest's onion service.
pub const ONION_PORT: u16 = 7177;

/// Largest frame accepted on a stream.
pub const MAX_FRAME: usize = 1 << 20;

/// Idle outgoing streams are closed after this long; incoming ones a little
/// later, so the sender closes first.
const IDLE: Duration = Duration::from_secs(300);
const INCOMING_IDLE: Duration = Duration::from_secs(360);

/// Time a new incoming stream has to deliver its first frame.
const FIRST_FRAME: Duration = Duration::from_secs(30);

/// Time to receive a frame's bytes once its length has arrived.
const FRAME_READ: Duration = Duration::from_secs(90);

/// Incoming streams served at once; a new one replaces the quietest.
const MAX_INCOMING_STREAMS: usize = 32;

/// Streams one rendezvous circuit may open at once.
const MAX_STREAMS_PER_CIRCUIT: u32 = 4;

/// First bootstrap, possibly through bridges.
const BOOTSTRAP: Duration = Duration::from_secs(240);

/// Reaching a contact's onion service, writing one frame to it, and a whole
/// send including waiting for an earlier send to the same contact: all
/// within the Dart side's three-minute send timeout.
const CONNECT: Duration = Duration::from_secs(75);
const WRITE: Duration = Duration::from_secs(40);
const SEND: Duration = Duration::from_secs(170);

/// Frame events waiting for Dart, in bytes; further frames are dropped
/// (their senders retry), command results never are.
const MAX_QUEUED_FRAME_BYTES: usize = 32 << 20;

static RUNTIME: LazyLock<Runtime> =
    LazyLock::new(|| Runtime::new().expect("create Conest Tor Tokio runtime"));

/// Replies must outlive a stop so callers can finish. Progress and incoming
/// frames only belong to the service that emitted them.
enum Event {
    Reply(String),
    Progress(u64, String),
    Frame(u64, String),
}

#[derive(Default)]
struct Events {
    queue: VecDeque<Event>,
    frame_bytes: usize,
}

impl Events {
    fn push(&mut self, event: Event, generation: u64) -> bool {
        match &event {
            Event::Frame(owner, _) | Event::Progress(owner, _) if *owner != generation => {
                return false;
            }
            Event::Frame(_, data) => {
                if data.len() > MAX_QUEUED_FRAME_BYTES - self.frame_bytes {
                    return false;
                }
                self.frame_bytes += data.len();
            }
            _ => {}
        }
        self.queue.push_back(event);
        true
    }

    fn pop(&mut self) -> Option<String> {
        match self.queue.pop_front()? {
            Event::Frame(_, data) => {
                self.frame_bytes -= data.len();
                Some(data)
            }
            Event::Reply(data) | Event::Progress(_, data) => Some(data),
        }
    }

    fn retire(&mut self) {
        self.queue.retain(|event| matches!(event, Event::Reply(_)));
        self.frame_bytes = 0;
    }
}

static EVENTS: LazyLock<(Mutex<Events>, Condvar)> =
    LazyLock::new(|| (Mutex::new(Events::default()), Condvar::new()));
static STATE: LazyLock<Mutex<Option<TorState>>> = LazyLock::new(|| Mutex::new(None));

/// One start at a time; `stop` bumps the generation and wakes a start in
/// progress, which then gives up instead of installing a client.
static START: LazyLock<AsyncMutex<()>> = LazyLock::new(|| AsyncMutex::new(()));
static GENERATION: AtomicU64 = AtomicU64::new(0);
static CANCEL: LazyLock<Notify> = LazyLock::new(Notify::new);

type Outgoing = Arc<AsyncMutex<Option<(DataStream, Instant)>>>;

/// Outgoing streams by onion host, each behind its own lock so one slow
/// contact does not hold back sends to the others.
static OUTGOING: LazyLock<Mutex<HashMap<String, Outgoing>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// The local web entrance (see `tor_proxy.rs`), while Tor runs.
static WEB_PROXY: LazyLock<Mutex<Option<(u64, proxy::WebProxy)>>> =
    LazyLock::new(|| Mutex::new(None));
static WEB_PROXY_START: LazyLock<AsyncMutex<()>> = LazyLock::new(|| AsyncMutex::new(()));

struct TorState {
    client: Arc<TorClient<PreferredRuntime>>,
    service: Arc<RunningOnionService>,
    address: String,
    tasks: JoinSet<()>,
}

fn push_event(event: Event) {
    let (events, ready) = &*EVENTS;
    if let Ok(mut events) = events.lock()
        && events.push(event, GENERATION.load(Ordering::SeqCst))
    {
        ready.notify_one();
    }
}

/// Queues a received frame unless too many bytes already wait for Dart.
fn push_frame(generation: u64, frame: &[u8]) {
    let event = json!({
        "type": "frame",
        "data": base64::engine::general_purpose::STANDARD.encode(frame),
    })
    .to_string();
    push_event(Event::Frame(generation, event));
}

/// Waits up to `timeout` for the next event (JSON).
pub fn next_event(timeout: Duration) -> Option<String> {
    let (events, ready) = &*EVENTS;
    let guard = events.lock().ok()?;
    let (mut guard, _) = ready
        .wait_timeout_while(guard, timeout, |events| events.queue.is_empty())
        .ok()?;
    guard.pop()
}

/// Queues one command; its outcome arrives as a `result` event carrying the
/// command's `requestId`.
pub fn call(request: Value) -> Result<()> {
    let generation = GENERATION.load(Ordering::SeqCst);
    let op = request["op"]
        .as_str()
        .context("missing Tor operation")?
        .to_owned();
    let request_id = request["requestId"].as_str().unwrap_or_default().to_owned();
    queue(op.clone(), request_id, async move {
        run(&op, &request, generation).await
    });
    Ok(())
}

/// Bind queued work to the service that accepted the command. A stop may
/// otherwise run before the first poll of a queued start, proxy or send.
fn queue(
    op: String,
    request_id: String,
    work: impl Future<Output = Result<Value>> + Send + 'static,
) {
    install_crypto_provider();
    RUNTIME.spawn(async move {
        // A panic still answers the command instead of leaving it to time
        // out.
        let outcome = match AssertUnwindSafe(work).catch_unwind().await {
            Ok(outcome) => outcome,
            Err(panic) => Err(anyhow!(
                "Tor {op} failed: {}",
                panic
                    .downcast_ref::<String>()
                    .map(String::as_str)
                    .or_else(|| panic.downcast_ref::<&str>().copied())
                    .unwrap_or("internal error")
            )),
        };
        let response = match outcome {
            Ok(value) => {
                json!({"type": "result", "requestId": request_id, "ok": true, "value": value})
            }
            Err(error) => json!({
                "type": "result",
                "requestId": request_id,
                "ok": false,
                "error": format!("{error:#}"),
            }),
        };
        push_event(Event::Reply(response.to_string()));
    });
}

const REQUEST_ID_BYTES: usize = 24;
const ONION_BYTES: usize = 62;
const SEND_HEADER: usize = REQUEST_ID_BYTES + ONION_BYTES;

fn owned_frame(input: &[u8]) -> Option<(String, String, Vec<u8>)> {
    if input.len() <= SEND_HEADER || input.len() > SEND_HEADER + MAX_FRAME {
        return None;
    }
    let (id, rest) = input.split_at(REQUEST_ID_BYTES);
    let (onion, data) = rest.split_at(ONION_BYTES);
    if !id.iter().all(u8::is_ascii_hexdigit)
        || !onion.ends_with(b".onion")
        || !onion[..56]
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || (b'2'..=b'7').contains(byte))
    {
        return None;
    }
    Some((
        std::str::from_utf8(id).ok()?.to_owned(),
        std::str::from_utf8(onion).ok()?.to_owned(),
        data.to_vec(),
    ))
}

/// Queue one raw send using the existing request ID and result queue. No
/// Dart pointer crosses the asynchronous boundary. False means no handoff.
///
/// # Safety
/// The caller supplies `len` readable bytes for this call only. The first
/// 24 are the ASCII request ID, the next 62 the destination onion host.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_tor_send_frame_v1(input: *const u8, len: usize) -> bool {
    if input.is_null() || len <= SEND_HEADER || len > SEND_HEADER + MAX_FRAME {
        return false;
    }
    std::panic::catch_unwind(|| {
        let generation = GENERATION.load(Ordering::SeqCst);
        // SAFETY: The caller holds this bounded range alive until return.
        let input = unsafe { std::slice::from_raw_parts(input, len) };
        let Some((id, onion, data)) = owned_frame(input) else {
            return false;
        };
        queue("send".to_owned(), id, send_frame(onion, data, generation));
        true
    })
    .unwrap_or(false)
}

/// Arti builds its TLS settings from rustls's process-wide provider, which
/// rustls cannot choose by itself here because dependencies enable both
/// ring and aws-lc-rs. Everything else in the library passes its provider
/// explicitly, so this only decides Arti's.
fn install_crypto_provider() {
    static INSTALL: Once = Once::new();
    INSTALL.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

async fn run(op: &str, request: &Value, generation: u64) -> Result<Value> {
    match op {
        "start" => start(request, generation).await,
        "stop" => {
            stop(generation).await;
            Ok(Value::Null)
        }
        "send" => send(request, generation).await,
        "proxy" => web_proxy(request, generation).await,
        "status" => Ok(json!({
            "running": STATE.lock().map(|state| state.is_some()).unwrap_or(false),
        })),
        other => Err(anyhow!("unknown Tor operation {other}")),
    }
}

/// Opens (or returns) the local web entrance for this app's own requests,
/// answering only the given user name and password. Tor must be running.
async fn web_proxy(request: &Value, generation: u64) -> Result<Value> {
    let user = request["user"].as_str().context("missing user")?.to_owned();
    let password = request["password"]
        .as_str()
        .context("missing password")?
        .to_owned();
    let client = session_client(generation)?;
    let _single = WEB_PROXY_START.lock().await;
    {
        let state = STATE.lock().map_err(|_| anyhow!("Tor state poisoned"))?;
        if GENERATION.load(Ordering::SeqCst) != generation || state.is_none() {
            bail!("Tor was stopped");
        }
        let web = WEB_PROXY
            .lock()
            .map_err(|_| anyhow!("Tor proxy state poisoned"))?;
        if let Some((owner, running)) = web.as_ref()
            && *owner == generation
            && !running.task.is_finished()
        {
            if !running.matches(&user, &password) {
                bail!("Tor proxy belongs to another local session");
            }
            return Ok(json!({"port": running.port}));
        }
    }
    let started = unless_stopped(generation, proxy::start(client, user, password)).await??;
    let port = started.port;
    // Keep installation atomic with stop's generation change. A prepared
    // listener is aborted on drop if this session has already been retired.
    let state = STATE.lock().map_err(|_| anyhow!("Tor state poisoned"))?;
    if GENERATION.load(Ordering::SeqCst) != generation || state.is_none() {
        bail!("Tor was stopped");
    }
    let mut web = WEB_PROXY
        .lock()
        .map_err(|_| anyhow!("Tor proxy state poisoned"))?;
    *web = Some((generation, started));
    Ok(json!({"port": port}))
}

fn session_client(generation: u64) -> Result<Arc<TorClient<PreferredRuntime>>> {
    let state = STATE.lock().map_err(|_| anyhow!("Tor state poisoned"))?;
    if GENERATION.load(Ordering::SeqCst) != generation {
        bail!("Tor was stopped");
    }
    Ok(state.as_ref().context("Tor is not running")?.client.clone())
}

/// The running service's address, unless `stop` came after `generation`.
/// `stop` changes the generation under the same lock.
fn running_address(generation: u64) -> Result<Option<String>> {
    let state = STATE.lock().map_err(|_| anyhow!("Tor state poisoned"))?;
    if GENERATION.load(Ordering::SeqCst) != generation {
        bail!("Tor was stopped");
    }
    Ok(state.as_ref().map(|state| state.address.clone()))
}

/// Runs `work` unless `stop` is called first.
async fn unless_stopped<T>(generation: u64, work: impl Future<Output = T>) -> Result<T> {
    // Registered before the check, so a stop in between still wakes it.
    let cancelled = CANCEL.notified();
    if GENERATION.load(Ordering::SeqCst) != generation {
        bail!("Tor was stopped");
    }
    match select(Box::pin(work), Box::pin(cancelled)).await {
        Either::Left((value, _)) if GENERATION.load(Ordering::SeqCst) == generation => Ok(value),
        _ => bail!("Tor was stopped"),
    }
}

/// Bootstraps Tor (through bridges when given) and launches the onion
/// service; answers with its address.
async fn start(request: &Value, generation: u64) -> Result<Value> {
    let _single = START.lock().await;
    if let Some(address) = running_address(generation)? {
        return Ok(json!({"address": address}));
    }
    let state_dir = request["stateDir"].as_str().context("missing stateDir")?;
    let cache_dir = request["cacheDir"].as_str().context("missing cacheDir")?;
    let mut builder = TorClientConfigBuilder::from_directories(state_dir, cache_dir);
    let mut bridges = 0;
    for line in request["bridges"].as_array().into_iter().flatten() {
        let line = line.as_str().context("bridge lines are strings")?.trim();
        if line.is_empty() {
            continue;
        }
        let bridge: BridgeConfigBuilder = line
            .parse()
            .map_err(|error| anyhow!("bad bridge line: {error}"))?;
        builder.bridges().bridges().push(bridge);
        bridges += 1;
    }
    if let Some(path) = request["transportPath"].as_str() {
        let mut transport = TransportConfigBuilder::default();
        transport
            .protocols(vec![
                "obfs4".parse()?,
                "webtunnel".parse()?,
                "snowflake".parse()?,
                "meek_lite".parse()?,
            ])
            .path(CfgPath::new(path.to_owned()))
            .run_on_startup(false);
        builder.bridges().transports().push(transport);
    }
    if bridges > 0 {
        builder
            .bridges()
            .enabled(arti_client::config::BoolOrAuto::Explicit(true));
    }
    let config = builder.build().context("Tor configuration")?;
    let client = TorClient::builder()
        .config(config)
        .create_unbootstrapped_async()
        .await
        .context("create Tor client")?;
    // Dropping the set also aborts partially started workers on any error
    // between bootstrap and installation of the service.
    let mut tasks = JoinSet::new();
    let mut progress = client.bootstrap_events();
    tasks.spawn(async move {
        while let Some(status) = progress.next().await {
            let update = json!({
                "type": "bootstrap",
                "fraction": status.as_frac(),
                "ready": status.ready_for_traffic(),
                "detail": status.to_string(),
            });
            push_event(Event::Progress(generation, update.to_string()));
        }
    });
    unless_stopped(generation, timeout(BOOTSTRAP, client.bootstrap()))
        .await?
        .map_err(|_| anyhow!("Tor did not connect within four minutes"))?
        .context("connect to Tor")?;

    let nickname = request["nickname"].as_str().unwrap_or("conest");
    let mut service_config = OnionServiceConfigBuilder::default();
    service_config
        .nickname(
            nickname
                .parse()
                .map_err(|error| anyhow!("bad nickname: {error}"))?,
        )
        .max_concurrent_streams_per_circuit(MAX_STREAMS_PER_CIRCUIT)
        .rate_limit_at_intro(Some(TokenBucketConfig::new(10, 50)));
    let service_config = service_config
        .build()
        .context("onion service configuration")?;
    // A just-stopped service may still hold its keystore lock briefly.
    let mut attempt = 0;
    let (service, requests) = loop {
        match client.launch_onion_service(service_config.clone()) {
            Ok(Some(launched)) => break launched,
            Ok(None) => bail!("onion services are disabled"),
            Err(_) if attempt < 10 => {
                attempt += 1;
                unless_stopped(generation, tokio::time::sleep(Duration::from_millis(500))).await?;
            }
            Err(error) => return Err(error).context("launch onion service"),
        }
    };
    let address = service
        .onion_address()
        .ok_or_else(|| anyhow!("the onion service has no address yet"))?
        .display_unredacted()
        .to_string();
    tasks.spawn(accept_streams(requests, generation));
    {
        // Checked and installed under the lock `stop` changes the
        // generation under, so a stop cannot slip in between.
        let mut state = STATE.lock().map_err(|_| anyhow!("Tor state poisoned"))?;
        if GENERATION.load(Ordering::SeqCst) != generation {
            bail!("Tor was stopped");
        }
        *state = Some(TorState {
            client,
            service,
            address: address.clone(),
            tasks,
        });
    }
    Ok(json!({"address": address}))
}

/// Streams being read, by id: when they last delivered a frame (or were
/// accepted), and how to end them.
type Readers = Arc<Mutex<HashMap<u64, (Instant, AbortHandle)>>>;

/// Serves streams contacts open to the onion service. When all slots are
/// taken, the stream quiet the longest makes room, so streams that send
/// nothing cannot keep contacts out for long.
async fn accept_streams(
    requests: impl futures_util::Stream<Item = RendRequest> + Send,
    generation: u64,
) {
    let mut streams = std::pin::pin!(handle_rend_requests(requests));
    let active: Readers = Arc::new(Mutex::new(HashMap::new()));
    // Owned here: aborting this task drops the set and every reader.
    let mut readers = JoinSet::new();
    let mut next_id = 0u64;
    while let Some(stream_request) = streams.next().await {
        while readers.try_join_next().is_some() {}
        let wanted = matches!(
            stream_request.request(),
            IncomingStreamRequest::Begin(begin) if begin.port() == ONION_PORT
        );
        if !wanted {
            let _ = stream_request.shutdown_circuit();
            continue;
        }
        let Ok(mut map) = active.lock() else { return };
        if map.len() >= MAX_INCOMING_STREAMS {
            let quietest = map
                .iter()
                .min_by_key(|(_, (heard, _))| *heard)
                .map(|(id, _)| *id);
            if let Some((_, handle)) = quietest.and_then(|id| map.remove(&id)) {
                handle.abort();
            }
        }
        let id = next_id;
        next_id += 1;
        let tracker = active.clone();
        let handle = readers.spawn(async move {
            if let Ok(stream) = stream_request.accept(Connected::new_empty()).await {
                read_frames(stream, generation, || {
                    if let Ok(mut map) = tracker.lock() {
                        if let Some(entry) = map.get_mut(&id) {
                            entry.0 = Instant::now();
                        }
                    }
                })
                .await;
            }
            if let Ok(mut map) = tracker.lock() {
                map.remove(&id);
            }
        });
        map.insert(id, (Instant::now(), handle));
    }
}

/// Stops the onion service and Tor; a start in progress gives up.
async fn stop(retired: u64) {
    // Change generation atomically with both installation and event
    // admission. A second queued stop cannot retire a restarted service.
    let state = {
        let mut state = STATE.lock().unwrap_or_else(|error| error.into_inner());
        if GENERATION.load(Ordering::SeqCst) != retired {
            return;
        }
        let mut events = EVENTS.0.lock().unwrap_or_else(|error| error.into_inner());
        GENERATION.fetch_add(1, Ordering::SeqCst);
        events.retire();
        drop(events);
        // Wake only the retiring service's operations. A new start must
        // pass the state lock before it can register for cancellation.
        CANCEL.notify_waiters();
        if let Ok(mut outgoing) = OUTGOING.lock() {
            outgoing.clear();
        }
        state.take()
    };
    if let Ok(mut web) = WEB_PROXY.lock()
        && web.as_ref().is_some_and(|(owner, _)| *owner == retired)
    {
        web.take();
    }
    let Some(state) = state else { return };
    drop(state.tasks);
    let mut status = state.service.status_events();
    drop(state.service);
    drop(state.client);
    // Wait (briefly) for the service to let go of its keys, so a restart
    // or deleting the state directory does not race it.
    let _ = timeout(Duration::from_secs(5), async {
        while let Some(update) = status.next().await {
            if update.state() == State::Shutdown {
                break;
            }
        }
    })
    .await;
}

/// Reads length-prefixed frames from an incoming stream until it ends,
/// idles or misbehaves; [heard] runs after each frame. A new stream must
/// deliver its first frame quickly; after that it may idle longer.
async fn read_frames(mut stream: DataStream, generation: u64, heard: impl Fn()) {
    let mut idle = FIRST_FRAME;
    loop {
        let mut header = [0u8; 4];
        match timeout(idle, stream.read_exact(&mut header)).await {
            Ok(Ok(_)) => {}
            _ => return,
        }
        let length = u32::from_be_bytes(header) as usize;
        if length == 0 || length > MAX_FRAME {
            return;
        }
        // Grows as bytes arrive rather than trusting the length up front.
        let mut frame = Vec::with_capacity(length.min(64 << 10));
        let read = timeout(FRAME_READ, async {
            let mut chunk = [0u8; 16 << 10];
            while frame.len() < length {
                let wanted = (length - frame.len()).min(chunk.len());
                let count = stream.read(&mut chunk[..wanted]).await?;
                if count == 0 {
                    return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof));
                }
                frame.extend_from_slice(&chunk[..count]);
            }
            Ok(())
        })
        .await;
        match read {
            Ok(Ok(())) => {
                push_frame(generation, &frame);
                heard();
                idle = INCOMING_IDLE;
            }
            _ => return,
        }
    }
}

/// Sends one frame to the onion service `onion` (a `.onion` host), within
/// [`SEND`] overall; `stop` ends it.
async fn send(request: &Value, generation: u64) -> Result<Value> {
    let onion = request["onion"]
        .as_str()
        .context("missing onion")?
        .to_owned();
    anyhow::ensure!(
        onion.ends_with(".onion") && onion.len() == 62,
        "not a v3 onion address"
    );
    let data = base64::engine::general_purpose::STANDARD
        .decode(request["data"].as_str().context("missing data")?)?;
    anyhow::ensure!(!data.is_empty() && data.len() <= MAX_FRAME, "frame size");
    send_frame(onion, data, generation).await
}

async fn send_frame(onion: String, data: Vec<u8>, generation: u64) -> Result<Value> {
    let client = session_client(generation)?;
    match timeout(
        SEND,
        unless_stopped(generation, deliver(client, onion, data, generation)),
    )
    .await
    {
        Ok(Ok(result)) => result,
        Ok(Err(stopped)) => Err(stopped),
        Err(_) => Err(anyhow!("sending over Tor timed out")),
    }
}

async fn deliver(
    client: Arc<TorClient<PreferredRuntime>>,
    onion: String,
    data: Vec<u8>,
    generation: u64,
) -> Result<Value> {
    let slot = {
        let mut outgoing = OUTGOING.lock().map_err(|_| anyhow!("Tor state poisoned"))?;
        if GENERATION.load(Ordering::SeqCst) != generation {
            bail!("Tor was stopped");
        }
        // Forget streams idle too long, but never a slot some send holds
        // or is about to lock.
        outgoing.retain(|host, slot| {
            host == &onion
                || Arc::strong_count(slot) > 1
                || slot
                    .try_lock()
                    .map(|guard| {
                        guard
                            .as_ref()
                            .is_some_and(|(_, used)| used.elapsed() < IDLE)
                    })
                    .unwrap_or(true)
        });
        outgoing.entry(onion.clone()).or_default().clone()
    };
    let mut slot = slot.lock().await;
    if slot
        .as_ref()
        .is_some_and(|(_, used)| used.elapsed() >= IDLE)
    {
        *slot = None;
    }
    // A cached stream may have died; one fresh attempt follows a failure.
    for attempt in 0..2 {
        if attempt == 1 || slot.is_none() {
            let stream = timeout(CONNECT, client.connect((onion.as_str(), ONION_PORT)))
                .await
                .map_err(|_| anyhow!("the contact's onion service did not answer"))?
                .context("reach the contact's onion service")?;
            *slot = Some((stream, Instant::now()));
        }
        let (stream, used) = slot.as_mut().expect("just connected");
        let written = timeout(WRITE, async {
            stream.write_all(&(data.len() as u32).to_be_bytes()).await?;
            stream.write_all(&data).await?;
            stream.flush().await
        })
        .await;
        match written {
            Ok(Ok(())) => {
                *used = Instant::now();
                return Ok(Value::Null);
            }
            failed => {
                *slot = None;
                if attempt == 1 {
                    return match failed {
                        Ok(Err(error)) => Err(error).context("send over Tor"),
                        _ => Err(anyhow!("sending over Tor timed out")),
                    };
                }
            }
        }
    }
    unreachable!()
}

#[cfg(test)]
mod send_tests {
    use super::*;

    // Both bridge tests use the process-wide queue consumed by next_event.
    static TEST_EVENTS: Mutex<()> = Mutex::new(());

    fn packet(size: usize) -> Vec<u8> {
        let mut bytes = format!("{}{}.onion", "01ab".repeat(6), "q".repeat(56)).into_bytes();
        bytes.resize(SEND_HEADER + size, 255);
        bytes
    }

    #[test]
    fn native_handoff_takes_one_bounded_private_frame() {
        for size in [1, MAX_FRAME] {
            let mut input = packet(size);
            let (id, host, data) = owned_frame(&input).unwrap();
            input.fill(0);
            assert_eq!(id, "01ab".repeat(6));
            assert_eq!(host, format!("{}.onion", "q".repeat(56)));
            assert_eq!(data.len(), size);
            assert!(data.iter().all(|byte| *byte == 255));
        }
        for size in [0, MAX_FRAME + 1] {
            assert!(owned_frame(&packet(size)).is_none());
        }
        for index in [0, REQUEST_ID_BYTES - 1, REQUEST_ID_BYTES, SEND_HEADER - 1] {
            let mut input = packet(1);
            input[index] = b'!';
            // SAFETY: Input is a live owned test vector.
            assert!(!unsafe { conest_tor_send_frame_v1(input.as_ptr(), input.len()) });
        }
    }

    #[tokio::test]
    async fn delayed_commands_cannot_borrow_the_next_service() {
        let stale = GENERATION.load(Ordering::SeqCst).wrapping_sub(1);
        let request = json!({
            "onion": format!("{}.onion", "q".repeat(56)), "data": "AQ==",
            "user": "fixture", "password": "fixture"
        });
        for op in ["start", "proxy", "send"] {
            assert_eq!(
                run(op, &request, stale).await.unwrap_err().to_string(),
                "Tor was stopped"
            );
        }
    }

    #[test]
    fn stop_retires_queued_and_late_frames_but_preserves_pending_replies() {
        let _guard = TEST_EVENTS.lock().unwrap();
        let generation = GENERATION.load(Ordering::SeqCst);
        let frame = [1, 2, 3];
        push_event(Event::Progress(generation, "old".into()));
        push_event(Event::Reply("first".into()));
        push_frame(generation, &frame);
        push_event(Event::Reply("second".into()));
        assert!(EVENTS.0.lock().unwrap().frame_bytes > 0);

        RUNTIME.block_on(stop(generation));
        assert_eq!(EVENTS.0.lock().unwrap().frame_bytes, 0);
        let current = GENERATION.load(Ordering::SeqCst);
        assert_eq!(current, generation.wrapping_add(1));
        push_frame(generation, &frame);
        push_event(Event::Progress(generation, "too late".into()));
        push_frame(current, &frame);
        RUNTIME.block_on(stop(generation));
        assert_eq!(GENERATION.load(Ordering::SeqCst), current);
        assert_eq!(next_event(Duration::ZERO).as_deref(), Some("first"));
        assert_eq!(next_event(Duration::ZERO).as_deref(), Some("second"));
        let event: Value = serde_json::from_str(&next_event(Duration::ZERO).unwrap()).unwrap();
        assert_eq!(event, json!({"type": "frame", "data": "AQID"}));
        assert_eq!(EVENTS.0.lock().unwrap().frame_bytes, 0);
        assert!(next_event(Duration::ZERO).is_none());
    }

    #[test]
    fn queue_budget_rejects_an_extra_frame_and_keeps_replies() {
        let mut events = Events {
            frame_bytes: MAX_QUEUED_FRAME_BYTES - 1,
            ..Events::default()
        };
        assert!(events.push(Event::Frame(1, "a".into()), 1));
        assert!(!events.push(Event::Frame(1, "b".into()), 1));
        assert!(events.push(Event::Reply("reply".into()), 1));
        assert_eq!(events.pop().as_deref(), Some("a"));
        assert_eq!(events.frame_bytes, MAX_QUEUED_FRAME_BYTES - 1);
        events.retire();
        assert_eq!(events.pop().as_deref(), Some("reply"));
        assert_eq!(events.frame_bytes, 0);
    }

    #[test]
    fn raw_and_legacy_sends_report_the_same_stopped_service() {
        let _guard = TEST_EVENTS.lock().unwrap();
        assert!(STATE.lock().unwrap().is_none());
        let input = packet(3);
        // SAFETY: The whole packet stays alive through the synchronous copy.
        assert!(unsafe { conest_tor_send_frame_v1(input.as_ptr(), input.len()) });
        let reply = || -> Value {
            serde_json::from_str(&next_event(Duration::from_secs(3)).unwrap()).unwrap()
        };
        let raw = reply();
        assert_eq!(raw["requestId"], "01ab".repeat(6));
        assert_eq!(raw["ok"], false);
        assert_eq!(raw["error"], "Tor is not running");
        call(json!({
            "op": "send", "requestId": "01ab".repeat(6),
            "onion": format!("{}.onion", "q".repeat(56)), "data": "////"
        }))
        .unwrap();
        assert_eq!(raw, reply());
    }
}
