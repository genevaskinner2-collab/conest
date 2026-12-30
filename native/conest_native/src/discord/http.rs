//! Public-client OAuth and fixed Discord routes. A directory grant remains
//! read-only. A separately authorized incoming webhook can post to its own
//! channel. Neither access nor webhook tokens enter the Dart response.
//! Only the worker isolate waits for HTTP, retirement signals cancellation.
mod posting;

use super::{automated, discord};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use matrix_sdk::reqwest::{self, Client, header, redirect};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    ffi::c_void,
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    runtime::{Builder, Runtime},
    sync::watch,
};

const TOKEN: &str = "/api/oauth2/token";
const ME: &str = "/api/v10/users/@me";
const GUILDS: &str = "/api/v10/users/@me/guilds";
const LINKS: &str = "/api/v10/users/@me/connections";
const ACCESS: &str = "/api/v10/oauth2/@me";
const INVITE: &str = "invite";
const PICTURE: &str = "picture";
const REDIRECT: &str = "http://127.0.0.1:53217/conest/discord";
const MAX_INPUT: usize = 16 * 1024;
const MAX_BODY: usize = 1024 * 1024;
const DEADLINE: Duration = Duration::from_secs(25);

/// No credential, URL or provider text in an error response.
enum Error {
    Invalid,
    Cancelled,
    Unavailable,
    TimedOut,
    Refused(discord::Failure),
    OAuth(&'static str),
    Channel(&'static str),
}

impl Error {
    fn reply(self) -> Value {
        use discord::Failure;
        let error = match self {
            Self::Invalid => "invalid",
            Self::Cancelled => "cancelled",
            Self::Unavailable | Self::Refused(Failure::Unavailable) => "unavailable",
            Self::TimedOut => "timeout",
            Self::Refused(Failure::Denied) => "denied",
            Self::Refused(Failure::Expired) => "expired",
            // Previous callers still retire this rejected grant.
            Self::OAuth(issue) => return json!({"error":"expired","issue":issue}),
            Self::Channel(issue) => return json!({"error":"channel","issue":issue}),
            Self::Refused(Failure::Limited(seconds)) => {
                return json!({"error":"rateLimited","seconds":seconds});
            }
        };
        json!({"error":error})
    }
}

fn rejected_grant(body: &[u8]) -> Error {
    serde_json::from_slice::<Value>(body)
        .ok()
        .and_then(|row| discord::oauth_issue(row["error"].as_str()?, true))
        .map_or(Error::Refused(discord::Failure::Expired), Error::OAuth)
}

impl From<reqwest::Error> for Error {
    fn from(error: reqwest::Error) -> Self {
        if error.is_timeout() {
            Self::TimedOut
        } else {
            Self::Unavailable
        }
    }
}

struct Grant {
    application: String,
    connections: bool,
    bearer: String,
    expires: Instant,
    opening: Option<Instant>,
    expected: Option<String>,
    identified: bool,
    guilds: HashSet<String>,
}

fn ascii(value: &str, limit: usize) -> bool {
    !value.is_empty() && value.len() <= limit && value.bytes().all(|c| c.is_ascii_graphic())
}

/// Encode only the validated OAuth fields. The body is never placed in a
/// request URL. Application secrets and alternate redirect URIs are rejected.
fn encode(fields: &[(&str, &str)]) -> String {
    use std::fmt::Write;
    let mut body = String::new();
    for &(key, value) in fields {
        if !body.is_empty() {
            body.push('&');
        }
        body.push_str(key);
        body.push('=');
        for byte in value.bytes() {
            if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
                body.push(char::from(byte));
            } else {
                let _ = write!(body, "%{byte:02X}");
            }
        }
    }
    body
}

struct Exchange<'a> {
    application: &'a str,
    expected: Option<&'a str>,
    connections: bool,
    body: String,
}

impl<'a> Exchange<'a> {
    fn parse(input: &'a Value, previous: Option<&Grant>) -> Option<Self> {
        let form = input["form"].as_object()?;
        let application = form.get("client_id")?.as_str()?;
        discord::snowflake(application)?;
        if application.len() < 15 {
            return None;
        }
        let connections = input["connections"].as_bool()?;
        let expected = match &input["expected"] {
            Value::Null => None,
            id => Some(id.as_str()?),
        };
        let grant = form.get("grant_type")?.as_str()?;
        let mut fields = vec![("client_id", application), ("grant_type", grant)];
        match grant {
            "authorization_code" if previous.is_none() && expected.is_none() && form.len() == 5 => {
                let code = form.get("code")?.as_str()?;
                let verifier = form.get("code_verifier")?.as_str()?;
                if !ascii(code, 2048)
                    || verifier.len() != 43
                    || !verifier
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
                    || form.get("redirect_uri")?.as_str()? != REDIRECT
                {
                    return None;
                }
                fields.extend([
                    ("code", code),
                    ("code_verifier", verifier),
                    ("redirect_uri", REDIRECT),
                ]);
            }
            "refresh_token" if form.len() == 3 => {
                discord::snowflake(expected?)?;
                let refresh = form.get("refresh_token")?.as_str()?;
                if !ascii(refresh, 4096)
                    || previous.is_some_and(|p| {
                        !p.identified
                            || p.opening.is_some()
                            || p.expected.as_deref() != expected
                            || p.connections != connections
                            || p.application != application
                    })
                {
                    return None;
                }
                fields.push(("refresh_token", refresh));
            }
            _ => return None,
        }
        Some(Self {
            application,
            expected,
            connections,
            body: encode(&fields),
        })
    }

    fn install(
        self,
        active: &mut Option<Grant>,
        started: Instant,
        mut data: Value,
    ) -> Option<Value> {
        let seconds = data["expires_in"].as_u64()?;
        discord::grant(
            self.connections,
            data["token_type"].as_str()?,
            data["scope"].as_str()?,
            seconds,
        )?;
        let Value::String(bearer) = data["access_token"].take() else {
            return None;
        };
        if !ascii(&bearer, 4096) {
            return None;
        }
        let refresh = data["refresh_token"].take();
        if !refresh.is_null() && !ascii(refresh.as_str()?, 4096) {
            return None;
        }
        let expires = started.checked_add(Duration::from_secs(seconds))?;
        let guilds = active.take().map(|old| old.guilds).unwrap_or_default();
        *active = Some(Grant {
            application: self.application.to_owned(),
            connections: self.connections,
            bearer,
            expires,
            opening: self
                .expected
                .is_none()
                .then(|| started + Duration::from_secs(discord::OPENING_SECONDS)),
            expected: self.expected.map(str::to_owned),
            identified: false,
            guilds,
        });
        Some(
            json!({"token_type":"Bearer","expires_in":seconds,"scope":data["scope"],"refresh_token":refresh}),
        )
    }
}

impl Grant {
    fn expired(&self, now: Instant) -> bool {
        self.expires <= now || self.opening.is_some_and(|end| end <= now)
    }

    /// A public lookup still requires this account to be active. It must
    /// never go through the bearer-bearing self-service route list.
    fn invite_request(&self, client: &Client, input: &Value) -> Option<reqwest::RequestBuilder> {
        let code = input["code"].as_str()?;
        if !self.identified
            || self.opening.is_some()
            || self.expected.as_deref()? != input["expected"].as_str()?
            || discord::invite_code(code)? != code
            || !input["form"].is_null()
        {
            return None;
        }
        Some(client.get(format!(
            "https://discord.com/api/v10/invites/{code}?with_counts=true"
        )))
    }

    fn route(&self, path: &str) -> Option<String> {
        if path == ME {
            return Some(ME.into());
        }
        if !self.identified || self.opening.is_some() && path != GUILDS {
            return None;
        }
        match path {
            ACCESS => Some(ACCESS.into()),
            GUILDS => Some(format!(
                "{GUILDS}?with_counts=true&limit={}",
                discord::MAX_GUILDS
            )),
            LINKS if self.connections => Some(LINKS.into()),
            _ => {
                let server = path
                    .strip_prefix("/api/v10/users/@me/guilds/")?
                    .strip_suffix("/member")?;
                discord::snowflake(server)?;
                self.guilds
                    .contains(server)
                    .then(|| format!("{GUILDS}/{server}/member"))
            }
        }
    }

    fn accept(&mut self, path: &str, data: &Value) -> Option<()> {
        if path == ME {
            self.identified = false;
            let id = data["id"].as_str()?;
            discord::snowflake(id)?;
            if self
                .expected
                .as_ref()
                .is_some_and(|expected| expected != id)
                || automated(data)
            {
                return None;
            }
            self.expected = Some(id.to_owned());
            self.identified = true;
        } else if path == GUILDS {
            let rows = data.as_array()?;
            if rows.len() > discord::MAX_GUILDS {
                return None;
            }
            let mut ids = HashSet::with_capacity(rows.len());
            for guild in rows {
                let id = guild["id"].as_str()?;
                discord::snowflake(id)?;
                if !ids.insert(id.to_owned()) {
                    return None;
                }
            }
            self.guilds = ids;
            self.opening = None;
        }
        Some(())
    }
}

#[derive(Default)]
struct Transport {
    client: Option<Client>,
    grant: Option<Grant>,
    retry: Option<Instant>,
    image_only: bool,
    channel: Option<posting::Channel>,
}

impl Transport {
    fn client(&mut self) -> Result<Client, Error> {
        if let Some(client) = &self.client {
            return Ok(client.clone());
        }
        let client = Client::builder()
            .https_only(true)
            .redirect(redirect::Policy::none())
            .retry(reqwest::retry::never())
            .no_gzip()
            .connect_timeout(Duration::from_secs(15))
            .timeout(DEADLINE)
            .user_agent("Conest (https://github.com/glitch-228/conest, OAuth2)")
            .build()?;
        self.client = Some(client.clone());
        Ok(client)
    }

    /// A one-shot ticket has no grant or previous HTTP client. It cannot
    /// be converted to or from a login, even after an unsuccessful read.
    fn image_request(
        &mut self,
        input: &Value,
    ) -> Result<(reqwest::RequestBuilder, discord::Rendition), Error> {
        if self.grant.is_some()
            || self.client.is_some()
            || self.image_only
            || !input.as_object().is_some_and(|obj| {
                obj.keys()
                    .all(|key| matches!(key.as_str(), "path" | "source" | "expected" | "guild"))
            })
        {
            return Err(Error::Invalid);
        }
        let owner = input["expected"].as_str().ok_or(Error::Invalid)?;
        let guild = match input.get("guild") {
            None | Some(Value::Null) => None,
            Some(id) => Some(id.as_str().ok_or(Error::Invalid)?),
        };
        let path = input["source"].as_str().ok_or(Error::Invalid)?;
        let image = discord::Rendition::for_path(owner, guild, path).ok_or(Error::Invalid)?;
        self.image_only = true;
        let request = self
            .client()?
            .get(format!(
                "https://cdn.discordapp.com{path}?size={}",
                image.edge()
            ))
            .header(header::ACCEPT, "image/png")
            .timeout(Duration::from_secs(12));
        Ok((request, image))
    }

    async fn image(&mut self, input: &Value) -> Result<Value, Error> {
        let (request, image) = self.image_request(input)?;
        let mut response = request.send().await?;
        if response.status().as_u16() == 429 {
            let retry = response
                .headers()
                .get(header::RETRY_AFTER)
                .and_then(|v| v.to_str().ok()?.parse::<f64>().ok());
            return Err(Error::Refused(discord::failure(429, false, retry, None)));
        }
        let mime = response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|value| value.split(';').next());
        if response.status().as_u16() != 200
            || !mime.is_some_and(|v| v.trim().eq_ignore_ascii_case("image/png"))
            || response
                .content_length()
                .is_some_and(|n| n > image.max_bytes() as u64)
        {
            return Err(Error::Unavailable);
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await? {
            if chunk.len() > image.max_bytes() - bytes.len() {
                return Err(Error::Unavailable);
            }
            bytes.extend_from_slice(&chunk);
        }
        image_reply(image, &bytes)
    }

    async fn execute(&mut self, input: &Value) -> Result<Value, Error> {
        if self.image_only {
            return Err(Error::Invalid);
        }
        if input["path"] == PICTURE {
            return self.image(input).await;
        }
        if input["path"] == "channelForget" {
            return self.forget_channel(input);
        }
        let started = Instant::now();
        if let Some(deadline) = self.retry
            && deadline > started
        {
            let wait = (deadline - started).as_secs_f64().ceil() as u32;
            return Err(Error::Refused(discord::Failure::Limited(wait)));
        }
        let path = input["path"].as_str().ok_or(Error::Invalid)?;
        if let Some(action) = posting::Action::parse(path) {
            return self.channel_action(action, input).await;
        }
        let exchange = if path == TOKEN {
            Some(Exchange::parse(input, self.grant.as_ref()).ok_or(Error::Invalid)?)
        } else {
            None
        };
        let request = if let Some(form) = &exchange {
            self.client()?
                .post("https://discord.com/api/oauth2/token")
                .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
                .body(form.body.clone())
        } else {
            if !input["form"].is_null() {
                return Err(Error::Invalid);
            }
            let grant = self.grant.as_ref().ok_or(Error::Invalid)?;
            if grant.expired(started) {
                return Err(Error::Refused(discord::Failure::Expired));
            }
            let client = self.client()?;
            let active = self.grant.as_ref().ok_or(Error::Invalid)?;
            if path == INVITE {
                active
                    .invite_request(&client, input)
                    .ok_or(Error::Invalid)?
            } else {
                let route = active.route(path).ok_or(Error::Invalid)?;
                client
                    .get(format!("https://discord.com{route}"))
                    .bearer_auth(&active.bearer)
            }
        };
        let JsonReply {
            status,
            retry,
            bytes,
            ..
        } = send_bounded(request, path == INVITE).await?;
        if exchange.is_none()
            && self
                .grant
                .as_ref()
                .is_some_and(|grant| grant.expired(Instant::now()))
        {
            self.grant = None;
            return Err(Error::Refused(discord::Failure::Expired));
        }
        // No OAuth credential was sent. An absent, forbidden or malformed
        // invite cannot expire an otherwise valid login.
        if path == INVITE && status != 429 {
            return match status {
                200 => Ok(serde_json::from_slice::<Value>(&bytes)
                    .ok()
                    .and_then(|row| super::server_invite(input["code"].as_str()?, &row))
                    .unwrap_or(Value::Null)),
                400..=499 => Ok(Value::Null),
                _ => Err(Error::Unavailable),
            };
        }
        if status != 200 {
            let failure = self.failure(status, exchange.is_some(), retry, &bytes);
            if matches!(failure, discord::Failure::Expired) {
                self.grant = None;
                self.channel = None;
                if exchange.is_some() {
                    return Err(rejected_grant(&bytes));
                }
            }
            return Err(Error::Refused(failure));
        }
        let data = serde_json::from_slice::<Value>(&bytes).map_err(|_| Error::Invalid)?;
        match exchange {
            Some(form) => form
                .install(&mut self.grant, started, data)
                .ok_or(Error::Invalid),
            None => {
                self.grant
                    .as_mut()
                    .and_then(|g| g.accept(path, &data))
                    .ok_or(Error::Invalid)?;
                if path == GUILDS {
                    self.retire_missing_channel();
                }
                Ok(data)
            }
        }
    }

    fn failure(
        &mut self,
        status: u16,
        exchange: bool,
        retry: Option<f64>,
        bytes: &[u8],
    ) -> discord::Failure {
        let delay = if status == 429 {
            serde_json::from_slice::<Value>(bytes)
                .ok()
                .and_then(|data| data["retry_after"].as_f64())
        } else {
            None
        };
        let failure = discord::failure(status, exchange, retry, delay);
        if let discord::Failure::Limited(seconds) = failure {
            self.retry = Some(Instant::now() + Duration::from_secs(u64::from(seconds)));
        }
        failure
    }
}

struct JsonReply {
    status: u16,
    retry: Option<f64>,
    bytes: Vec<u8>,
    date: Option<header::HeaderValue>,
}

/// All JSON responses have the same size ceiling and fixed-origin client.
async fn send_bounded(
    request: reqwest::RequestBuilder,
    independent: bool,
) -> Result<JsonReply, Error> {
    let mut response = request.send().await?;
    let status = response.status().as_u16();
    let date = if response
        .headers()
        .get_all(header::DATE)
        .iter()
        .nth(1)
        .is_none()
    {
        response.headers_mut().remove(header::DATE)
    } else {
        None
    };
    let retry = response
        .headers()
        .get(header::RETRY_AFTER)
        .and_then(|v| v.to_str().ok()?.parse::<f64>().ok());
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        if chunk.len() > MAX_BODY - bytes.len() {
            if status == 200 {
                return Err(if independent {
                    Error::Unavailable
                } else {
                    Error::Invalid
                });
            }
            bytes.clear();
            break;
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(JsonReply {
        status,
        retry,
        bytes,
        date,
    })
}

/// Keep the JSON HTTP contract. Both conversion steps run off the UI
/// thread, and the isolate returns the bounded binary to its owning view.
fn image_reply(image: discord::Rendition, bytes: &[u8]) -> Result<Value, Error> {
    let header = bytes.first_chunk::<24>().ok_or(Error::Unavailable)?;
    if !image.accepts(bytes.len() as u64, header) {
        return Err(Error::Unavailable);
    }
    Ok(Value::String(STANDARD.encode(bytes)))
}

#[derive(Default)]
struct Session {
    transport: Mutex<Transport>,
    stopped: watch::Sender<bool>,
}

static NEXT: AtomicUsize = AtomicUsize::new(1);
static LOGINS: LazyLock<Mutex<HashMap<usize, Arc<Session>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static RUNTIME: LazyLock<Option<Runtime>> = LazyLock::new(|| {
    Builder::new_multi_thread()
        .worker_threads(1)
        .thread_name("conest-discord")
        .enable_all()
        .build()
        .ok()
});

/// Worker threads may still be starting when the profile is retired. A
/// watch channel covers cancellation both before and during the HTTP wait.
async fn wait_for<T>(
    mut cancelled: watch::Receiver<bool>,
    work: impl Future<Output = Result<T, Error>>,
) -> Result<T, Error> {
    if *cancelled.borrow_and_update() {
        return Err(Error::Cancelled);
    }
    tokio::select! {
        biased;
        _=cancelled.changed()=>Err(Error::Cancelled),
        result=tokio::time::timeout(DEADLINE,work)=>result.unwrap_or(Err(Error::TimedOut)),
    }
}

fn request(handle: usize, input: &[u8]) -> Result<Value, Error> {
    let session = LOGINS
        .lock()
        .ok()
        .and_then(|all| all.get(&handle).cloned())
        .ok_or(Error::Cancelled)?;
    let mut transport = session
        .transport
        .try_lock()
        .map_err(|_| Error::Unavailable)?;
    let command = serde_json::from_slice(input).map_err(|_| Error::Invalid)?;
    let runtime = RUNTIME.as_ref().ok_or(Error::Unavailable)?;
    let result = runtime.block_on(wait_for(
        session.stopped.subscribe(),
        transport.execute(&command),
    ))?;
    if *session.stopped.borrow() {
        return Err(Error::Cancelled);
    }
    Ok(result)
}

/// Allocate an opaque login handle without starting a network thread.
/// The pointer is a non-reused index, never a pointer into native storage.
#[unsafe(no_mangle)]
pub extern "C" fn conest_discord_http_open_v1() -> *mut c_void {
    let Ok(mut logins) = LOGINS.lock() else {
        return std::ptr::null_mut();
    };
    // An additional slot is needed while replacing a grant.
    if logins.len() >= discord::MAX_SESSIONS + 1 {
        return std::ptr::null_mut();
    }
    let Ok(id) = NEXT.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
    else {
        return std::ptr::null_mut();
    };
    logins.insert(id, Arc::new(Session::default()));
    std::ptr::without_provenance_mut(id)
}

/// Idempotent. Can be called from the UI or a Dart native finalizer.
#[unsafe(no_mangle)]
pub extern "C" fn conest_discord_http_close_v1(handle: *mut c_void) {
    let session = LOGINS
        .lock()
        .ok()
        .and_then(|mut all| all.remove(&handle.addr()));
    if let Some(session) = session {
        session.stopped.send_replace(true);
    }
}

/// Wait for a single authorized request in a worker isolate.
///
/// # Safety
/// Caller provides a readable input of len bytes and disjoint writable
/// output of capacity bytes valid for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_discord_http_call_v1(
    handle: *mut c_void,
    input: *const u8,
    len: usize,
    output: *mut u8,
    capacity: usize,
) -> i32 {
    if input.is_null()
        || output.is_null()
        || !(1..=MAX_INPUT).contains(&len)
        || !(1..=MAX_BODY + 1024).contains(&capacity)
    {
        return -1;
    }
    // SAFETY: caller provides the checked, disjoint slices above.
    let bytes = unsafe { std::slice::from_raw_parts(input, len) };
    let mut out = unsafe { std::slice::from_raw_parts_mut(output, capacity) };
    let answer = std::panic::catch_unwind(|| request(handle.addr(), bytes))
        .unwrap_or(Err(Error::Unavailable));
    let reply = match answer {
        Ok(value) => {
            let mut result = json!({"ok":null});
            result["ok"] = value;
            result
        }
        Err(error) => error.reply(),
    };
    if serde_json::to_writer(&mut out, &reply).is_err() {
        return -1;
    }
    (capacity - out.len()) as i32
}

#[cfg(test)]
mod tests {
    use super::*;
    fn consent() -> Value {
        json!({"connections":false,"form":{"client_id":"100000000000000001","grant_type":"authorization_code","code":"a+b=c&d","redirect_uri":REDIRECT,"code_verifier":"v".repeat(43)}})
    }
    fn issued() -> Value {
        json!({"access_token":"synthetic-access","refresh_token":"rotated","scope":"identify guilds guilds.members.read","token_type":"Bearer","expires_in":3600,"extra":"private"})
    }

    #[test]
    fn only_a_bound_public_exchange_returns_vault_metadata() {
        let input = consent();
        let exchange = Exchange::parse(&input, None).unwrap();
        assert!(exchange.body.contains("&code=a%2Bb%3Dc%26d&"));
        assert!(
            exchange
                .body
                .contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A53217%2Fconest%2Fdiscord")
        );
        let mut grant = None;
        let reply = exchange
            .install(&mut grant, Instant::now(), issued())
            .unwrap();
        assert_eq!(
            reply,
            json!({"refresh_token":"rotated","scope":"identify guilds guilds.members.read","token_type":"Bearer","expires_in":3600})
        );
        assert_eq!(grant.as_ref().unwrap().bearer, "synthetic-access");
        assert!(Exchange::parse(&input, grant.as_ref()).is_none());
        for (field, value) in [
            ("client_secret", "bad"),
            ("redirect_uri", "http://localhost:53217/conest/discord"),
            ("code", ""),
            ("code_verifier", "short"),
            ("grant_type", "password"),
        ] {
            let mut changed = consent();
            changed["form"][field] = json!(value);
            assert!(Exchange::parse(&changed, None).is_none());
        }
    }

    #[test]
    fn verified_self_routes_are_closed_during_rotation_and_bound_to_the_same_consent() {
        let login = consent();
        let mut current = None;
        Exchange::parse(&login, None)
            .unwrap()
            .install(&mut current, Instant::now(), issued())
            .unwrap();
        let grant = current.as_mut().unwrap();
        assert!(grant.route(GUILDS).is_none());
        assert!(grant.accept(ME, &json!({"id":"1","bot":true})).is_none());
        grant.accept(ME, &json!({"id":"1"})).unwrap();
        assert!(grant.route(LINKS).is_none());
        assert_eq!(
            grant.route(GUILDS).unwrap(),
            "/api/v10/users/@me/guilds?with_counts=true&limit=200"
        );
        let member = "/api/v10/users/@me/guilds/4/member";
        assert!(grant.route(member).is_none());
        grant.accept(GUILDS, &json!([{"id":"4"}])).unwrap();
        assert_eq!(grant.route(member).unwrap(), member);
        for unknown in [
            "/api/v10/users/@me/channels",
            "/api/v10/users/4",
            "/api/v10/users/@me/guilds/4/member?foo",
            "https://discord.com/api/v10/users/@me",
            "/api/v10/users/@me/guilds/5/member",
        ] {
            assert!(grant.route(unknown).is_none());
        }
        let refresh = json!({"expected":"1","connections":false,"form":{"grant_type":"refresh_token","client_id":"100000000000000001","refresh_token":"rotated"}});
        for (key, value) in [("expected", json!("2")), ("connections", json!(true))] {
            let mut wrong = refresh.clone();
            wrong[key] = value;
            assert!(Exchange::parse(&wrong, current.as_ref()).is_none());
        }
        let mut wider = issued();
        wider["scope"] = json!("identify guilds guilds.members.read connections");
        assert!(
            Exchange::parse(&refresh, current.as_ref())
                .unwrap()
                .install(&mut current, Instant::now(), wider)
                .is_none()
        );
        Exchange::parse(&refresh, current.as_ref())
            .unwrap()
            .install(&mut current, Instant::now(), issued())
            .unwrap();
        let grant = current.as_mut().unwrap();
        assert!(grant.route(member).is_none());
        assert!(grant.accept(ME, &json!({"id":"2"})).is_none());
        assert!(grant.route(member).is_none());
        grant.accept(ME, &json!({"id":"1"})).unwrap();
        assert_eq!(grant.route(member).unwrap(), member);
    }

    #[test]
    fn pictures_require_a_fresh_credential_free_ticket_and_a_fixed_rendition() {
        let hash = "a_0123456789abcdef0123456789abcdef";
        let lookup = json!({"expected":"1","guild":"2","source":format!("/guilds/2/users/1/banners/{hash}.png"),"path":"picture"});
        let mut transport = Transport::default();
        for (key, value) in [
            ("form", "x"),
            ("expected", "3"),
            ("guild", "3"),
            ("source", "/avatars/1/../../other"),
        ] {
            let mut raw = lookup.clone();
            raw[key] = json!(value);
            assert!(transport.image_request(&raw).is_err());
        }
        let (request, image) = transport.image_request(&lookup).ok().unwrap();
        let request = request.build().unwrap();
        assert_eq!(request.method(), reqwest::Method::GET);
        assert_eq!(
            request.url().as_str(),
            format!("https://cdn.discordapp.com/guilds/2/users/1/banners/{hash}.png?size=512")
        );
        assert_eq!(request.headers()[header::ACCEPT], "image/png");
        assert!(!request.headers().contains_key(header::AUTHORIZATION));
        assert!(!request.headers().contains_key(header::COOKIE));
        assert!(transport.image_request(&lookup).is_err());
        let login = consent();
        let mut authenticated = Transport::default();
        Exchange::parse(&login, None)
            .unwrap()
            .install(&mut authenticated.grant, Instant::now(), issued())
            .unwrap();
        assert!(authenticated.image_request(&lookup).is_err());
        let mut png = *b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\0\0\x02\0\0\0\0\x80abcdefghi";
        let response = image_reply(image, &png).ok().unwrap();
        assert_eq!(STANDARD.decode(response.as_str().unwrap()).unwrap(), png);
        png[19] = 1;
        assert!(image_reply(image, &png).is_err());
    }

    #[test]
    fn public_invite_is_a_separate_get_without_grant_or_cookies() {
        let mut current = None;
        let input = consent();
        Exchange::parse(&input, None)
            .unwrap()
            .install(&mut current, Instant::now(), issued())
            .unwrap();
        let grant = current.as_mut().unwrap();
        let client = Transport::default().client().ok().unwrap();
        let lookup = json!({"expected":"1","code":"a-b","path":"invite"});
        assert!(grant.invite_request(&client, &lookup).is_none());
        grant.accept(ME, &json!({"id":"1"})).unwrap();
        assert!(grant.invite_request(&client, &lookup).is_none());
        grant.accept(GUILDS, &json!([])).unwrap();
        assert!(grant.route(INVITE).is_none());
        assert!(grant.route("/api/v10/invites/a-b").is_none());
        let request = grant
            .invite_request(&client, &lookup)
            .unwrap()
            .build()
            .unwrap();
        assert_eq!(request.method(), reqwest::Method::GET);
        assert_eq!(
            request.url().as_str(),
            "https://discord.com/api/v10/invites/a-b?with_counts=true"
        );
        assert!(!request.headers().contains_key(header::AUTHORIZATION));
        assert!(!request.headers().contains_key(header::COOKIE));
        for (key, value) in [
            ("expected", "2"),
            ("code", "../"),
            ("code", "discord.gg/a-b"),
            ("form", "x"),
        ] {
            let mut other = lookup.clone();
            other[key] = json!(value);
            assert!(grant.invite_request(&client, &other).is_none());
        }
    }

    #[test]
    fn incomplete_grants_allow_only_identity_and_list_reads_until_expiry() {
        let login = consent();
        let started = Instant::now();
        let mut current = None;
        Exchange::parse(&login, None)
            .unwrap()
            .install(&mut current, started, issued())
            .unwrap();
        let grant = current.as_mut().unwrap();
        grant.accept(ME, &json!({"id":"1"})).unwrap();
        assert!(grant.route(ACCESS).is_none());
        assert!(grant.route(ME).is_some());
        assert!(grant.route(GUILDS).is_some());
        let end = started + Duration::from_secs(discord::OPENING_SECONDS);
        assert!(!grant.expired(end - Duration::from_millis(1)));
        assert!(grant.expired(end));
        let refresh = json!({"expected":"1","connections":false,"form":{"grant_type":"refresh_token","client_id":"100000000000000001","refresh_token":"rotated"}});
        assert!(Exchange::parse(&refresh, Some(grant)).is_none());
        assert!(
            grant
                .accept(GUILDS, &json!([{"id":"4"},{"id":"4"}]))
                .is_none()
        );
        assert!(grant.expired(end));
        grant.accept(GUILDS, &json!([])).unwrap();
        assert!(!grant.expired(end));
        assert!(grant.route(ACCESS).is_some());
    }

    #[test]
    fn rejected_grant_preserves_previous_error_and_omits_response_details() {
        let response =
            rejected_grant(br#"{"error":"unauthorized_client","error_description":"private"}"#);
        assert_eq!(
            response.reply(),
            json!({"error":"expired","issue":"application"})
        );
        for body in [
            &b"not json"[..],
            br#"{"error":"unknown","token":"ignored"}"#,
        ] {
            assert_eq!(rejected_grant(body).reply(), json!({"error":"expired"}));
        }
    }

    #[test]
    fn retiring_a_grant_cancels_worker_admission_and_outstanding_waits() {
        let one = conest_discord_http_open_v1();
        let two = conest_discord_http_open_v1();
        assert!(!one.is_null() && one != two);
        let pending = LOGINS.lock().unwrap()[&one.addr()].clone();
        let cancelled = pending.stopped.subscribe();
        let cancel = one.addr();
        let result = RUNTIME
            .as_ref()
            .unwrap()
            .block_on(wait_for::<()>(cancelled, async move {
                conest_discord_http_close_v1(std::ptr::without_provenance_mut(cancel));
                std::future::pending().await
            }));
        assert!(matches!(result, Err(Error::Cancelled)));
        assert!(matches!(request(one.addr(), b"{}"), Err(Error::Cancelled)));
        assert!(matches!(request(two.addr(), b"{}"), Err(Error::Invalid)));
        conest_discord_http_close_v1(one);
        conest_discord_http_close_v1(two);
        assert!(matches!(request(two.addr(), b"{}"), Err(Error::Cancelled)));
    }
}
