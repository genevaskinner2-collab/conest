//! Discord directory, consent and channel posting policy. Credentials and the bot
//! carrier never enter this module.

use std::collections::{HashMap, HashSet, VecDeque};

pub const MAX_GUILDS: usize = 200;
pub const MAX_SESSIONS: usize = 64;

/// The refresh credential never crosses this boundary. A slot identifies
/// one grant for one person, even after an application or consent change.
#[derive(Clone, Copy)]
pub struct Session<'a> {
    pub id: &'a str,
    pub username: &'a str,
    pub application: &'a str,
    pub connections: bool,
}

impl Session<'_> {
    fn valid(&self) -> bool {
        self.application.len() >= 15
            && snowflake(self.application).is_some()
            && snowflake(self.id).is_some()
            && label(self.username) == Some(self.username)
    }
}

pub enum SessionEdit<'a> {
    Open,
    Forget(&'a str),
    Authorize(Session<'a>),
    Reauthorize {
        expected: &'a str,
        connections: bool,
        next: Session<'a>,
    },
    Renew {
        expected: &'a str,
        next: Session<'a>,
    },
}

/// Returns the source indexes for the next vault record. None means insert
/// the newly issued grant. The newest authorization appears first. Refresh
/// retains its slot and cannot silently change owner, app or consent.
pub fn session_plan(saved: &[Session<'_>], edit: SessionEdit<'_>) -> Option<Vec<Option<usize>>> {
    if saved.len() > MAX_SESSIONS {
        return None;
    }
    let mut ids = HashSet::with_capacity(saved.len());
    if !saved.iter().all(|s| s.valid() && ids.insert(s.id)) {
        return None;
    }
    let mut plan: Vec<_> = (0..saved.len()).map(Some).collect();
    let find = |id: &str| saved.iter().position(|s| s.id == id);
    match edit {
        SessionEdit::Open => {}
        SessionEdit::Forget(id) => {
            plan.remove(find(id)?);
        }
        SessionEdit::Authorize(next) => {
            if !next.valid() {
                return None;
            }
            if let Some(index) = find(next.id) {
                plan.remove(index);
            } else if plan.len() == MAX_SESSIONS {
                return None;
            }
            plan.insert(0, None);
        }
        SessionEdit::Renew { expected, next } | SessionEdit::Reauthorize { expected, next, .. } => {
            let index = find(expected)?;
            let previous = saved[index];
            // Only a new browser consent may change access to linked profiles.
            // A regular token rotation always keeps the existing choice.
            let reviewed = match edit {
                SessionEdit::Reauthorize { connections, .. } => connections,
                _ => previous.connections,
            };
            if !next.valid()
                || next.id != expected
                || next.application != previous.application
                || next.connections != reviewed
            {
                return None;
            }
            plan[index] = None;
        }
    }
    Some(plan)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Read<'a> {
    Authorize,
    Resume,
    Refresh,
    Member(&'a str),
    Connections,
    Authorization,
}

pub struct Access<'a> {
    pub owner: Option<&'a str>,
    pub connections: bool,
    pub can_refresh: bool,
    pub renew_in_us: Option<i64>,
    pub retry_in_us: i64,
    pub guilds: &'a [&'a str],
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Block {
    Invalid,
    Expired,
    RateLimited,
    Denied,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Exchange {
    AuthorizationCode,
    Refresh,
}

#[derive(PartialEq, Eq, Debug)]
pub struct Request<'a> {
    pub exchange: Option<Exchange>,
    pub identify: bool,
    pub target: Listing<'a>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Listing<'a> {
    Guilds,
    Connections,
    Authorization,
    Member(&'a str),
}

/// Decide the complete request sequence before touching a provider endpoint.
/// A scope or membership mismatch cannot consume a renewal. Every renewal
/// must verify the subject before the requested read is admitted.
pub fn request<'a>(
    access: &Access<'_>,
    expected: Option<&str>,
    action: Read<'a>,
) -> Result<Request<'a>, Block> {
    if access.retry_in_us > 0 {
        return Err(Block::RateLimited);
    }
    if expected.is_some_and(|id| snowflake(id).is_none()) || access.guilds.len() > MAX_GUILDS {
        return Err(Block::Invalid);
    }
    let initial = matches!(action, Read::Authorize | Read::Resume);
    if initial {
        if access.owner.is_some()
            || access.renew_in_us.is_some()
            || !access.guilds.is_empty()
            || expected.is_some() != (action == Read::Resume)
        {
            return Err(Block::Invalid);
        }
    } else if access.owner.is_none() || expected != access.owner {
        return Err(Block::Invalid);
    }
    let target = match action {
        Read::Member(id) if snowflake(id).is_some() && access.guilds.contains(&id) => {
            Listing::Member(id)
        }
        Read::Member(_) => return Err(Block::Invalid),
        Read::Connections if access.connections => Listing::Connections,
        Read::Connections => return Err(Block::Denied),
        Read::Authorization => Listing::Authorization,
        _ => Listing::Guilds,
    };
    let exchange = if action == Read::Authorize {
        Some(Exchange::AuthorizationCode)
    } else if action == Read::Resume || access.renew_in_us.ok_or(Block::Expired)? <= 0 {
        if !access.can_refresh {
            return Err(Block::Expired);
        }
        Some(Exchange::Refresh)
    } else {
        None
    };
    Ok(Request {
        exchange,
        identify: exchange.is_some() || target == Listing::Guilds,
        target,
    })
}

fn requested_scopes(links: bool) -> &'static [&'static str] {
    const SCOPES: [&str; 4] = ["identify", "guilds", "guilds.members.read", "connections"];
    &SCOPES[..if links { 4 } else { 3 }]
}

fn nonce(value: &str) -> bool {
    value.len() == 43
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

pub fn sign_in(application: &str, challenge: &str, state: &str, links: bool) -> Option<String> {
    valid_browser(application, challenge, state)?;
    Some(requested_scopes(links).join(" "))
}

fn valid_browser(application: &str, challenge: &str, state: &str) -> Option<()> {
    if application.len() < 15
        || snowflake(application).is_none()
        || !nonce(challenge)
        || !nonce(state)
        || state == challenge
    {
        return None;
    }
    Some(())
}

/// This consent never replaces or widens the directory login. Discord
/// chooses the destination interactively and supplies an incoming webhook.
pub fn channel_sign_in(application: &str, challenge: &str, state: &str) -> Option<&'static str> {
    valid_browser(application, challenge, state)?;
    Some("identify webhook.incoming")
}

/// Require a separate, application-bound incoming webhook object even
/// when the issuer lists only bearer scopes and omits the passthrough
/// scope. The access token is used once to verify the authorizing person.
pub fn channel_consent(
    application: &str,
    token_type: &str,
    scopes: &str,
    lifetime: u64,
    hook_type: u64,
    hook_application: &str,
) -> Option<()> {
    if application != hook_application
        || application.len() < 15
        || snowflake(application).is_none()
        || hook_type != 1
        || !token_type.eq_ignore_ascii_case("bearer")
        || !(1..=31_536_000).contains(&lifetime)
        || scopes.len() > 256
    {
        return None;
    }
    let mut identify = false;
    let mut webhook = false;
    for scope in scopes.split_ascii_whitespace() {
        match scope {
            "identify" if !identify => identify = true,
            "webhook.incoming" if !webhook => webhook = true,
            _ => return None,
        }
    }
    identify.then_some(())
}

/// Apply the same conservative UTF-16 limit as the composer. Preserve
/// spaces and line breaks in quoted or preformatted messages.
pub fn valid_channel_text(text: &str) -> bool {
    text.len() <= 8000
        && !text.trim().is_empty()
        && text.encode_utf16().count() <= 2000
        && !text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
}

/// Display a bounded aggregate, never member identities or externally
/// fetched custom emoji. Discord can omit the name of a deleted emoji.
pub fn channel_reaction<'a>(
    id: Option<&str>,
    name: Option<&'a str>,
    count: u64,
) -> Option<(Option<&'a str>, u32)> {
    let count = u32::try_from(count).ok().filter(|n| *n != 0)?;
    if let Some(id) = id {
        snowflake(id)?;
        if let Some(name) = name
            && (!(1..=32).contains(&name.len())
                || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'))
        {
            return None;
        }
    } else {
        let text = name?;
        if text.is_ascii()
            || text.len() > 128
            || text.chars().any(|c| {
                c.is_control()
                    || c.is_whitespace()
                    || (c.is_ascii() && !matches!(c, '#' | '*' | '0'..='9'))
                    || matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
            })
        {
            return None;
        }
    }
    Some((name, count))
}

/// One incoming webhook, one signed-in session. Only posts acknowledged by
/// Discord in this session can be reviewed or changed. A new revision also
/// invalidates old controls when an edit restores the exact original text.
#[derive(Default)]
pub struct ChannelPosts {
    revision: u64,
    entries: VecDeque<ChannelPost>,
}

struct ChannelPost {
    id: String,
    revision: u64,
    text: String,
    edited: Option<String>,
}

impl ChannelPosts {
    const LIMIT: usize = 20;

    /// Returns the new revision and any receipt that left the window.
    pub fn confirm(
        &mut self,
        id: &str,
        text: &str,
        edited: Option<&str>,
    ) -> Option<(u64, Option<String>)> {
        snowflake(id)?;
        if !valid_channel_text(text)
            || edited.is_some_and(|stamp| {
                !(1..=64).contains(&stamp.len()) || !stamp.bytes().all(|c| c.is_ascii_graphic())
            })
        {
            return None;
        }
        self.revision = self.revision.checked_add(1)?;
        self.entries.retain(|entry| entry.id != id);
        let expired = if self.entries.len() == Self::LIMIT {
            self.entries.pop_front().map(|old| old.id)
        } else {
            None
        };
        self.entries.push_back(ChannelPost {
            id: id.into(),
            revision: self.revision,
            text: text.into(),
            edited: edited.map(str::to_owned),
        });
        Some((self.revision, expired))
    }

    pub fn reviewed(&self, id: &str, revision: u64) -> Option<(&str, Option<&str>)> {
        let entry = self
            .entries
            .iter()
            .find(|entry| entry.id == id && entry.revision == revision)?;
        Some((&entry.text, entry.edited.as_deref()))
    }

    pub fn retire(&mut self, id: &str, revision: u64) {
        self.entries
            .retain(|entry| entry.id != id || entry.revision != revision);
    }
}

pub struct Redirect<'a> {
    pub state: &'a str,
    pub issuer: &'a str,
    pub code_length: Option<u64>,
    pub error: bool,
    pub duplicate: bool,
    pub implicit: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Admission {
    Ignore,
    Denied,
    Exchange,
}

/// Only consume an unambiguous response from Discord for this exact login.
/// The verifier and received code stay in the local browser adapter.
pub fn admit(issued: &str, reply: Redirect<'_>) -> Admission {
    if !nonce(issued)
        || reply.state != issued
        || reply.issuer != "https://discord.com"
        || reply.duplicate
        || reply.implicit
    {
        return Admission::Ignore;
    }
    match (reply.error, reply.code_length) {
        (true, None) => Admission::Denied,
        (false, Some(1..=2048)) => Admission::Exchange,
        _ => Admission::Ignore,
    }
}

pub struct Grant {
    pub renew_after_seconds: u64,
    pub connections: bool,
}

/// A replacement grant needs exactly the same consent as the first one.
/// Keep secrets with the platform HTTP client. Only non-secret metadata
/// participates in admission or scheduling decisions.
pub fn grant(
    include_connections: bool,
    token_type: &str,
    scope: &str,
    lifetime_seconds: u64,
) -> Option<Grant> {
    if !token_type.eq_ignore_ascii_case("bearer")
        || !(1..=31_536_000).contains(&lifetime_seconds)
        || scope.len() > 256
    {
        return None;
    }
    consent(include_connections, scope.split_ascii_whitespace())?;
    Some(Grant {
        renew_after_seconds: lifetime_seconds.saturating_sub(30.min(lifetime_seconds / 2)),
        connections: include_connections,
    })
}

pub fn consent<'a>(
    include_connections: bool,
    scopes: impl IntoIterator<Item = &'a str>,
) -> Option<()> {
    let required = requested_scopes(include_connections);
    let mut remaining = (1u8 << required.len()) - 1;
    for value in scopes {
        let bit = 1u8 << required.iter().position(|&scope| scope == value)?;
        if remaining & bit == 0 {
            return None;
        }
        remaining &= !bit;
    }
    (remaining == 0).then_some(())
}

/// Only these standardized OAuth refusal codes change the recovery
/// instructions. Never surface provider descriptions or callback URLs.
pub fn oauth_issue(code: &str, exchange: bool) -> Option<&'static str> {
    match code {
        "invalid_client"
        | "unauthorized_client"
        | "unsupported_grant_type"
        | "unsupported_response_type" => Some("application"),
        "invalid_scope" => Some("scope"),
        "invalid_grant" => Some("expired"),
        "access_denied" if !exchange => Some("denied"),
        "temporarily_unavailable" | "server_error" if !exchange => Some("unavailable"),
        _ => None,
    }
}

/// A fresh authorization can be completed only within the original
/// grant's opening window. Retrying never extends it or rotates the grant.
pub const OPENING_SECONDS: u64 = 180;

pub fn continuation_us(
    error: &str,
    elapsed_us: u64,
    renew_in_us: i64,
    retry_in_us: i64,
) -> Option<u64> {
    if !matches!(error, "readTimeout" | "unavailable" | "rateLimited")
        || error == "rateLimited" && retry_in_us <= 0
    {
        return None;
    }
    let left = (OPENING_SECONDS * 1_000_000)
        .checked_sub(elapsed_us)?
        .min(u64::try_from(renew_in_us).ok()?);
    // Don't offer a retry that cannot even start before its deadline.
    (left.saturating_sub(retry_in_us.max(0) as u64) >= 2_000_000).then_some(left)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    Expired,
    Denied,
    Limited(u32),
    Unavailable,
}

/// A failed membership lookup need not invalidate other guilds. A revoked
/// grant must end the session. Respect both sources of Discord retry timing.
pub fn failure(
    status: u16,
    exchange: bool,
    header_retry: Option<f64>,
    body_retry: Option<f64>,
) -> Failure {
    match status {
        401 => Failure::Expired,
        400 if exchange => Failure::Expired,
        403 => Failure::Denied,
        429 => {
            let seconds = [header_retry, body_retry]
                .into_iter()
                .flatten()
                .filter(|s| s.is_finite() && *s >= 0.0)
                .reduce(f64::max)
                .unwrap_or(60.0);
            Failure::Limited(seconds.ceil().clamp(1.0, 86400.0) as u32)
        }
        _ => Failure::Unavailable,
    }
}

pub fn snowflake(id: &str) -> Option<u64> {
    if id.is_empty()
        || id.len() > 20
        || id.starts_with('0')
        || !id.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    id.parse().ok()
}

pub fn locale(value: &str) -> Option<&str> {
    (!value.is_empty()
        && value.len() <= 32
        && value.split('-').all(|segment| {
            !segment.is_empty() && segment.bytes().all(|b| b.is_ascii_alphanumeric())
        }))
    .then_some(value)
}

/// Only extract a single invite path segment. Never send or open the
/// supplied URL, including its host, query or fragment.
pub fn invite_code(raw: &str) -> Option<&str> {
    if raw.len() > 256 {
        return None;
    }
    let raw = raw.trim();
    let code = [
        "https://discord.gg/",
        "discord.gg/",
        "https://discord.com/invite/",
        "discord.com/invite/",
    ]
    .into_iter()
    .find_map(|prefix| raw.strip_prefix(prefix))
    .unwrap_or(raw);
    (!code.is_empty()
        && code.len() <= 64
        && code
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-')))
    .then_some(code)
}

pub fn label(text: &str) -> Option<&str> {
    let value = text.trim();
    (!value.is_empty() && value.len() <= 512 && !value.chars().any(char::is_control))
        .then_some(value)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Role {
    Member,
    Manager,
    Administrator,
    Owner,
}

/// Permissions arrive as decimal strings. Ignore unknown upper bits but
/// keep recognized flags when Discord introduces wider bit fields.
pub fn permission_bits(value: &str) -> Option<u64> {
    if value.is_empty() || value.len() > 80 {
        return None;
    }
    value.bytes().try_fold(0_u64, |bits, byte| {
        byte.is_ascii_digit()
            .then(|| bits.wrapping_mul(10).wrapping_add(u64::from(byte - b'0')))
    })
}

// Only the guild-level summary is available, without channel overwrites.
const PRIVILEGES: &[(u32, &str)] = &[
    (5, "manageServer"),
    (4, "manageChannels"),
    (28, "manageRoles"),
    (33, "manageEvents"),
    (30, "manageExpressions"),
    (29, "manageWebhooks"),
    (7, "viewAuditLog"),
    (13, "manageMessages"),
    (34, "manageThreads"),
    (27, "manageNicknames"),
    (22, "muteMembers"),
    (40, "timeoutMembers"),
    (1, "kickMembers"),
    (2, "banMembers"),
];

pub enum Picture<'a> {
    Avatar,
    GuildIcon,
    Banner,
    MemberAvatar { guild: &'a str },
    MemberBanner { guild: &'a str },
}

/// Use a fixed static rendition. Unknown hash formats leave a placeholder,
/// never a caller-controlled URL or a reason to reject the whole directory.
pub fn picture_path(kind: Picture<'_>, id: &str, hash: Option<&str>) -> Option<String> {
    snowflake(id)?;
    let hash = hash?;
    let hex = hash.strip_prefix("a_").unwrap_or(hash);
    if hex.len() != 32
        || !hex
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    {
        return None;
    }
    let folder = match kind {
        Picture::Avatar => "avatars",
        Picture::GuildIcon => "icons",
        Picture::Banner => "banners",
        Picture::MemberBanner { guild } => {
            snowflake(guild)?;
            return Some(format!("/guilds/{guild}/users/{id}/banners/{hash}.png"));
        }
        Picture::MemberAvatar { guild } => {
            snowflake(guild)?;
            return Some(format!("/guilds/{guild}/users/{id}/avatars/{hash}.png"));
        }
    };
    Some(format!("/{folder}/{id}/{hash}.png"))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Rendition {
    Icon,
    Banner,
}

impl Rendition {
    pub fn edge(self) -> u32 {
        match self {
            Self::Icon => 128,
            Self::Banner => 512,
        }
    }

    pub fn max_bytes(self) -> usize {
        match self {
            Self::Icon => 128 * 1024,
            Self::Banner => 512 * 1024,
        }
    }

    /// Reconstruct and compare the entire projected path. A caller never
    /// supplies a host, query, extension, size or arbitrary path segment.
    pub fn for_path(owner: &str, guild: Option<&str>, path: &str) -> Option<Self> {
        snowflake(owner)?;
        if path.len() > 160 {
            return None;
        }
        let hash = path.rsplit_once('/')?.1.strip_suffix(".png")?;
        let (kind, id, rendition) = match guild {
            None if path.starts_with("/avatars/") => (Picture::Avatar, owner, Self::Icon),
            None => (Picture::Banner, owner, Self::Banner),
            Some(guild) if path.starts_with("/icons/") => (Picture::GuildIcon, guild, Self::Icon),
            Some(guild) if path.starts_with("/banners/") => (Picture::Banner, guild, Self::Banner),
            Some(guild) if path.contains("/avatars/") => {
                (Picture::MemberAvatar { guild }, owner, Self::Icon)
            }
            Some(guild) => (Picture::MemberBanner { guild }, owner, Self::Banner),
        };
        (picture_path(kind, id, Some(hash))? == path).then_some(rendition)
    }

    /// Bound both transferred bytes and declared dimensions before decode.
    pub fn accepts(self, bytes: u64, header: &[u8; 24]) -> bool {
        (33..=self.max_bytes() as u64).contains(&bytes)
            && &header[..16] == b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR"
            && header[16..]
                .chunks_exact(4)
                .all(|d| (1..=self.edge()).contains(&u32::from_be_bytes([d[0], d[1], d[2], d[3]])))
    }
}

pub fn picture_header(bytes: u64, header: &[u8; 24]) -> bool {
    Rendition::Icon.accepts(bytes, header)
}

pub struct Guild<'a> {
    pub id: &'a str,
    pub icon: Option<&'a str>,
    pub banner: Option<&'a str>,
    pub name: &'a str,
    pub owner: bool,
    pub permissions: u64,
    pub members: Option<u32>,
    pub online: Option<u32>,
    pub verified: bool,
    pub community: bool,
}

impl Guild<'_> {
    pub fn privileges(&self) -> impl Iterator<Item = &'static str> {
        let all = matches!(self.role(), Role::Administrator | Role::Owner);
        PRIVILEGES.iter().filter_map(move |&(bit, name)| {
            (all || self.permissions & (1u64 << bit) != 0).then_some(name)
        })
    }

    /// Roles are presentation hints. No permissions are granted by this view.
    pub fn role(&self) -> Role {
        if self.owner {
            Role::Owner
        } else if self.permissions & (1 << 3) != 0 {
            Role::Administrator
        } else if self.permissions & (1 << 5) != 0 {
            Role::Manager
        } else {
            Role::Member
        }
    }
}

/// Offline lists carry no membership, permissions or presence data. They
/// cannot be used to authorize an API request.
pub struct SavedServer<'a> {
    pub id: &'a str,
    pub name: &'a str,
}

pub fn saved_servers<'a>(
    expected: &str,
    owner: &str,
    saved_at_ms: u64,
    mut rows: Vec<SavedServer<'a>>,
) -> Option<Vec<SavedServer<'a>>> {
    if !(1..=253_402_300_799_999).contains(&saved_at_ms) {
        return None;
    }
    server_index(expected, owner, &mut rows)?;
    rows.sort_by_cached_key(|row| (row.name.to_lowercase(), row.id));
    Some(rows)
}

fn server_index<'a>(
    expected: &str,
    owner: &str,
    rows: &mut [SavedServer<'a>],
) -> Option<HashMap<&'a str, usize>> {
    if expected != owner || snowflake(owner).is_none() || rows.len() > MAX_GUILDS {
        return None;
    }
    let mut ids = HashMap::with_capacity(rows.len());
    for (index, row) in rows.iter_mut().enumerate() {
        snowflake(row.id)?;
        if ids.insert(row.id, index).is_some() {
            return None;
        }
        row.name = label(row.name)?;
    }
    Some(ids)
}

pub enum FavoriteEdit<'a> {
    Open,
    Refresh,
    Set { guild: &'a str, enabled: bool },
}

#[derive(Debug, PartialEq, Eq)]
pub struct FavoriteServers {
    /// Indexes into the supplied directory, favorites first.
    pub order: Vec<usize>,
    pub count: usize,
}

/// Keep local favorites in the order chosen by this user. A refresh
/// can remove a guild from view, but a favorite never grants membership
/// or introduces a server absent from the current directory.
pub fn favorite_servers(
    expected: &str,
    owner: &str,
    guilds: &[&str],
    favorites: &[&str],
    edit: FavoriteEdit<'_>,
) -> Option<FavoriteServers> {
    if expected != owner || guilds.len() > MAX_GUILDS || favorites.len() > MAX_GUILDS {
        return None;
    }
    snowflake(owner)?;
    let mut available = HashMap::with_capacity(guilds.len());
    for (i, &id) in guilds.iter().enumerate() {
        snowflake(id)?;
        if available.insert(id, i).is_some() {
            return None;
        }
    }
    let mut seen = HashSet::with_capacity(favorites.len());
    let mut order = Vec::with_capacity(guilds.len());
    for &id in favorites {
        snowflake(id)?;
        if !seen.insert(id) {
            return None;
        }
        match available.get(id) {
            Some(&i) => order.push(i),
            None if matches!(edit, FavoriteEdit::Refresh) => (),
            None => return None,
        }
    }
    if let FavoriteEdit::Set { guild, enabled } = edit {
        let &i = available.get(guild)?;
        if enabled && seen.insert(guild) {
            order.insert(0, i);
        } else if !enabled && seen.remove(guild) {
            order.retain(|&index| index != i);
        }
    }
    let count = order.len();
    for (index, &id) in guilds.iter().enumerate() {
        if !seen.contains(id) {
            order.push(index);
        }
    }
    Some(FavoriteServers { order, count })
}

#[derive(Clone, Copy)]
pub enum ServerOrder {
    Name,
    Newest,
    Members,
    Online,
}

pub enum ServerGroup {
    Any,
    Owner,
    Administrator,
    Community,
    Verified,
}

pub struct ServerQuery<'a> {
    pub group: ServerGroup,
    pub order: ServerOrder,
    pub managed: bool,
    pub favorites_only: bool,
    pub privilege: Option<&'a str>,
}

/// Name order comes from directory(). Stable secondary sorts keep this
/// tie-breaker, with unknown counts always below known counts. Favorites
/// remain together even when sorting by population or server creation.
pub fn find_servers(
    expected: &str,
    owner: &str,
    guilds: &[Guild<'_>],
    favorites: &[&str],
    query: ServerQuery<'_>,
) -> Option<Vec<usize>> {
    if guilds.len() > MAX_GUILDS
        || query
            .privilege
            .is_some_and(|p| !PRIVILEGES.iter().any(|&(_, key)| key == p))
    {
        return None;
    }
    let ids = guilds.iter().map(|g| g.id).collect::<Vec<_>>();
    let FavoriteServers { mut order, count } =
        favorite_servers(expected, owner, &ids, favorites, FavoriteEdit::Open)?;
    if query.favorites_only {
        order.truncate(count);
    }
    let (pinned, ordinary) = order.split_at_mut(count);
    if !matches!(query.order, ServerOrder::Name) {
        for rows in [pinned, ordinary] {
            rows.sort_by_cached_key(|&i| {
                use std::cmp::Reverse;
                let guild = &guilds[i];
                Reverse(match query.order {
                    ServerOrder::Name => None,
                    ServerOrder::Newest => snowflake(guild.id),
                    ServerOrder::Members => guild.members.map(u64::from),
                    ServerOrder::Online => guild.online.map(u64::from),
                })
            });
        }
    }
    order.retain(|&i| {
        let guild = &guilds[i];
        let group = match query.group {
            ServerGroup::Any => true,
            ServerGroup::Owner => guild.owner,
            ServerGroup::Administrator => matches!(guild.role(), Role::Administrator | Role::Owner),
            ServerGroup::Community => guild.community,
            ServerGroup::Verified => guild.verified,
        };
        group
            && (!query.managed || guild.role() != Role::Member)
            && query
                .privilege
                .is_none_or(|key| guild.privileges().any(|p| p == key))
    });
    Some(order)
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct ServerChanges {
    pub added: Vec<usize>,
    pub renamed: Vec<(usize, usize)>,
    pub absent: Vec<usize>,
}

/// Return references into each input in display order. A guild absent
/// from the last successful refresh does not imply the user left it.
pub fn server_changes(
    expected: &str,
    owner: &str,
    mut saved: Vec<SavedServer<'_>>,
    current_user: &str,
    mut current: Vec<SavedServer<'_>>,
) -> Option<ServerChanges> {
    let before = server_index(expected, owner, &mut saved)?;
    let now = server_index(expected, current_user, &mut current)?;
    let mut changes = ServerChanges::default();
    for (i, row) in current.iter().enumerate() {
        match before.get(row.id) {
            None => changes.added.push(i),
            Some(&old) if row.name != saved[old].name => changes.renamed.push((old, i)),
            _ => {}
        }
    }
    for (i, row) in saved.iter().enumerate() {
        if !now.contains_key(row.id) {
            changes.absent.push(i);
        }
    }
    Some(changes)
}

pub struct Directory<'a> {
    pub id: &'a str,
    pub username: &'a str,
    pub display: &'a str,
    pub guilds: Vec<Guild<'a>>,
}

/// Validate and replace the whole account directory atomically. A refreshed
/// credential must still belong to the same person. Never combine account
/// lists across updates or retain a guild absent from a successful refresh.
pub fn directory<'a>(
    expected: Option<&str>,
    id: &'a str,
    username: &'a str,
    display: Option<&'a str>,
    automated: bool,
    mut guilds: Vec<Guild<'a>>,
) -> Option<Directory<'a>> {
    snowflake(id)?;
    if automated || expected.is_some_and(|prior| prior != id) || guilds.len() > MAX_GUILDS {
        return None;
    }
    let username = label(username)?;
    let display = display.and_then(label).unwrap_or(username);
    let mut seen = HashSet::with_capacity(guilds.len());
    for guild in &mut guilds {
        if !seen.insert(snowflake(guild.id)?) {
            return None;
        }
        guild.name = label(guild.name)?;
    }
    guilds.sort_by_cached_key(|g| (g.name.to_lowercase(), g.id));
    Some(Directory {
        id,
        username,
        display,
        guilds,
    })
}

/// Discord snowflakes record creation in milliseconds since 2015-01-01.
pub fn created_at_ms(id: &str) -> Option<u64> {
    Some(1_420_070_400_000 + (snowflake(id)? >> 22))
}

/// Project recognized public profile badges only. Private flags, team
/// accounts and bot-only attributes are not personal badges.
pub fn public_badges(flags: u64) -> Vec<&'static str> {
    [
        (0, "staff"),
        (1, "partner"),
        (2, "hypeSquad"),
        (3, "bugHunter"),
        (6, "bravery"),
        (7, "brilliance"),
        (8, "balance"),
        (9, "earlySupporter"),
        (14, "bugHunter2"),
        (17, "earlyDeveloper"),
        (18, "moderator"),
    ]
    .into_iter()
    .filter_map(|(bit, name)| (flags & (1 << bit) != 0).then_some(name))
    .collect()
}

impl Directory<'_> {
    /// A tag may be cleared or hidden while Discord still returns the
    /// previous tag and server ID. Never link to an unlisted server.
    pub fn server_tag<'a>(
        &self,
        enabled: bool,
        id: Option<&'a str>,
        tag: Option<&'a str>,
    ) -> Option<(&'a str, &'a str)> {
        let id = id?;
        let tag = label(tag?)?;
        (enabled && tag.chars().count() <= 4 && self.guilds.iter().any(|g| g.id == id))
            .then_some((id, tag))
    }
}

/// Member details are transient, personal, and strictly scoped to one
/// authorized directory. Only list indexes leave the policy, never names.
pub const MAX_MEMBER_VIEWS: usize = 32;
const MAX_MEMBER_AGE_MS: u64 = 120_000;

pub fn member_views(
    expected: &str,
    owner: &str,
    guild: &str,
    now_ms: u64,
    saved: &[(&str, u64)],
    insert: bool,
) -> Option<Vec<Option<usize>>> {
    snowflake(guild)?;
    let MemberChecks { mut order, .. } = checked_members(expected, owner, now_ms, saved)?;
    let hit = order
        .iter()
        .position(|index| index.is_some_and(|i| saved[i].0 == guild));
    if let Some(position) = hit {
        if insert {
            order.remove(position);
        } else {
            order[..=position].rotate_right(1);
        }
    }
    if insert {
        order.insert(0, None);
        order.truncate(MAX_MEMBER_VIEWS);
    }
    Some(order)
}

pub struct MemberChecks {
    pub order: Vec<Option<usize>>,
    pub expires_ms: Option<u64>,
}

/// Browsing past checks must never count as a fresh membership request.
pub fn checked_members(
    expected: &str,
    owner: &str,
    now_ms: u64,
    saved: &[(&str, u64)],
) -> Option<MemberChecks> {
    snowflake(expected)?;
    if expected != owner || saved.len() > MAX_MEMBER_VIEWS {
        return None;
    }
    let mut seen = HashSet::with_capacity(saved.len());
    let mut order = Vec::with_capacity(saved.len() + 1);
    let mut expires_ms = None;
    for (index, &(id, sampled)) in saved.iter().enumerate() {
        if !seen.insert(snowflake(id)?) {
            return None;
        }
        // Never extend a sample's age on lookup. Discard entries in
        // the future if the system clock moved backwards.
        if let Some(age) = now_ms
            .checked_sub(sampled)
            .filter(|age| *age < MAX_MEMBER_AGE_MS)
        {
            let remaining = MAX_MEMBER_AGE_MS - age;
            expires_ms = Some(remaining.min(expires_ms.unwrap_or(remaining)));
            order.push(Some(index));
        }
    }
    Some(MemberChecks { order, expires_ms })
}

/// Discord Guild Member Flags, restricted to useful first-person status.
/// Completed tasks replace in-progress labels when the provider keeps both
/// bits. Unknown status never implies unrestricted access or a new grant.
pub fn membership_status(flags: u64, mute: bool, deaf: bool) -> Vec<&'static str> {
    let mut status = Vec::new();
    if flags & (1 << 4) != 0 {
        status.push("voiceGuest");
    }
    if flags & (1 << 7) != 0 {
        status.push("nameBlocked");
    }
    if flags & (1 << 10) != 0 {
        status.push("tagBlocked");
    }
    if mute {
        status.push("muted");
    }
    if deaf {
        status.push("deafened");
    }
    if flags & (1 << 1) != 0 {
        status.push("onboarded");
    } else if flags & (1 << 3) != 0 {
        status.push("onboarding");
    }
    if flags & (1 << 6) != 0 {
        status.push("guideComplete");
    } else if flags & (1 << 5) != 0 {
        status.push("guideStarted");
    }
    if flags & (1 << 2) != 0 {
        status.push("verificationExempt");
    }
    if flags & 1 != 0 {
        status.push("rejoined");
    }
    status
}

pub struct Membership<'a> {
    pub nickname: Option<&'a str>,
    pub role_count: usize,
}

/// The current-member route returns the user's own record. When the optional
/// user object is present, bind it to the account that requested the view.
pub fn membership<'a>(
    expected: &str,
    member: Option<&str>,
    guild: &str,
    nickname: Option<&'a str>,
    roles: &[&str],
) -> Option<Membership<'a>> {
    snowflake(expected)?;
    snowflake(guild)?;
    if member.is_some_and(|user| user != expected) || roles.len() > 250 {
        return None;
    }
    let mut distinct = HashSet::with_capacity(roles.len());
    for id in roles {
        if *id != guild {
            distinct.insert(snowflake(id)?);
        }
    }
    Some(Membership {
        nickname: nickname.and_then(label),
        role_count: distinct.len(),
    })
}

/// Read-only summary of third-party accounts linked to the active user.
/// The service-local ID only participates in deduplication. Never project
/// integration payloads or account IDs into the view. Report sharing
/// preferences only when Discord actually supplies them for a live link.
pub const MAX_CONNECTIONS: usize = 128;

#[derive(Clone, Copy)]
pub struct Connection<'a> {
    pub provider: &'a str,
    pub id: &'a str,
    pub name: &'a str,
    pub verified: bool,
    pub revoked: bool,
    pub visibility: u64,
    pub friend_sync: Option<bool>,
    pub activity: Option<bool>,
}

pub struct LinkedAccount<'a> {
    pub provider: &'a str,
    pub name: &'a str,
    pub verified: bool,
    pub revoked: bool,
    pub public: Option<bool>,
    pub friend_sync: Option<bool>,
    pub activity: Option<bool>,
}

pub fn connections<'a>(expected: &str, rows: &[Connection<'a>]) -> Option<Vec<LinkedAccount<'a>>> {
    snowflake(expected)?;
    if rows.len() > MAX_CONNECTIONS {
        return None;
    }
    let mut keys = HashSet::with_capacity(rows.len());
    let mut accounts = Vec::with_capacity(rows.len());
    for row in rows {
        let provider = label(row.provider)?;
        let id = label(row.id)?;
        if !keys.insert((provider, id)) {
            return None;
        }
        accounts.push(LinkedAccount {
            provider,
            name: label(row.name)?,
            verified: row.verified && !row.revoked,
            revoked: row.revoked,
            public: match row.visibility {
                0 => Some(false),
                1 => Some(true),
                _ => None,
            },
            friend_sync: if row.revoked { None } else { row.friend_sync },
            activity: if row.revoked { None } else { row.activity },
        });
    }
    accounts.sort_by_cached_key(|c| (c.provider, c.name.to_lowercase()));
    Some(accounts)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn channel_consent_is_distinct_from_directory_and_requires_identification() {
        let app = "100000000000000001";
        let challenge = "v".repeat(43);
        let state = "s".repeat(43);
        assert!(channel_sign_in(app, &state, &state).is_none());
        let request = channel_sign_in(app, &challenge, &state).unwrap();
        assert_eq!(request, "identify webhook.incoming");
        assert!(grant(false, "Bearer", request, 120).is_none());
        for scopes in [request, "webhook.incoming identify", "identify"] {
            assert!(channel_consent(app, "Bearer", scopes, 120, 1, app).is_some());
        }
        for scopes in [
            "webhook.incoming",
            "identify webhook.incoming bot",
            "identify identify",
            "identify webhook.incoming webhook.incoming",
            "identify messages.read",
            "identify guilds guilds.members.read",
        ] {
            assert!(channel_consent(app, "Bearer", scopes, 120, 1, app).is_none());
        }
        assert!(channel_consent(app, "Bot", request, 120, 1, app).is_none());
        assert!(channel_consent(app, "Bearer", request, 0, 1, app).is_none());
        assert!(channel_consent(app, "Bearer", request, 120, 2, app).is_none());
        assert!(channel_consent(app, "Bearer", request, 120, 1, "other").is_none());
    }

    #[test]
    fn channel_text_is_bounded_before_issuing_any_request() {
        assert!(valid_channel_text(&"🗺".repeat(1000)));
        assert!(valid_channel_text("  hello\n\t世界 @everyone  "));
        assert!(!valid_channel_text(&"🗺".repeat(1001)));
        assert!(!valid_channel_text(" \r\n\t "));
        assert!(!valid_channel_text("nul\0"));
    }

    #[test]
    fn channel_reactions_are_bounded_visible_counts_only() {
        for emoji in ["🧑🏽‍💻", "1️⃣", "❤️", "🇩🇪"] {
            assert_eq!(
                channel_reaction(None, Some(emoji), 2),
                Some((Some(emoji), 2))
            );
        }
        assert_eq!(channel_reaction(Some("1"), None, 1), Some((None, 1)));
        assert_eq!(
            channel_reaction(Some("1"), Some("cloud_9"), 3),
            Some((Some("cloud_9"), 3))
        );
        for bad in ["", "custom", "👍\n", "👍\u{202e}", "👍 https://example.org"] {
            assert!(channel_reaction(None, Some(bad), 1).is_none());
        }
        assert!(channel_reaction(Some("id"), Some("custom"), 1).is_none());
        assert!(channel_reaction(Some("1"), Some("custom:bad"), 1).is_none());
        assert!(channel_reaction(None, None, 1).is_none());
        assert!(channel_reaction(None, Some("👍"), 0).is_none());
        assert!(channel_reaction(None, Some("👍"), u64::MAX).is_none());
    }

    #[test]
    fn channel_receipts_are_scoped_bounded_and_revision_specific() {
        let mut posts = ChannelPosts::default();
        let original = posts.confirm("1", "one", None).unwrap().0;
        assert_eq!(posts.reviewed("1", original), Some(("one", None)));
        assert_eq!(ChannelPosts::default().reviewed("1", original), None);
        assert_eq!(posts.reviewed("2", original), None);
        let edit = posts.confirm("1", "two", Some("stamp")).unwrap().0;
        assert_eq!(posts.reviewed("1", edit), Some(("two", Some("stamp"))));
        let restored = posts.confirm("1", "one", Some("newer")).unwrap().0;
        posts.retire("1", original);
        assert_eq!(posts.reviewed("1", original), None);
        assert_eq!(posts.reviewed("1", edit), None);
        assert_eq!(posts.reviewed("1", restored), Some(("one", Some("newer"))));
        for id in 2..=20 {
            assert!(
                posts
                    .confirm(&id.to_string(), "message", None)
                    .unwrap()
                    .1
                    .is_none()
            );
        }
        let (last, expired) = posts.confirm("21", "new", None).unwrap();
        assert_eq!(expired.as_deref(), Some("1"));
        assert_eq!(posts.reviewed("1", restored), None);
        posts.retire("21", last);
        assert_eq!(posts.reviewed("21", last), None);
    }

    #[test]
    fn malformed_acknowledgements_never_replace_a_valid_receipt() {
        let mut posts = ChannelPosts::default();
        let saved = posts.confirm("42", "kept", None).unwrap().0;
        assert_eq!(posts.confirm("../42", "other", None), None);
        assert_eq!(posts.confirm("42", " ", None), None);
        assert_eq!(posts.confirm("42", "other", Some(&"x".repeat(65))), None);
        assert_eq!(posts.reviewed("42", saved), Some(("kept", None)));
    }

    #[test]
    fn user_operations_require_an_authorized_target_before_renewal() {
        let mut state = Access {
            owner: None,
            connections: false,
            can_refresh: false,
            renew_in_us: None,
            retry_in_us: 0,
            guilds: &[],
        };
        let login = request(&state, None, Read::Authorize).unwrap();
        assert_eq!(login.exchange, Some(Exchange::AuthorizationCode));
        assert!(login.identify);
        assert_eq!(
            request(&state, Some("1"), Read::Resume),
            Err(Block::Expired)
        );
        state.can_refresh = true;
        assert_eq!(
            request(&state, Some("1"), Read::Resume).unwrap().exchange,
            Some(Exchange::Refresh)
        );
        state.owner = Some("1");
        state.renew_in_us = Some(0);
        state.guilds = &["3"];
        assert_eq!(request(&state, None, Read::Authorize), Err(Block::Invalid));
        assert_eq!(
            request(&state, Some("1"), Read::Connections),
            Err(Block::Denied)
        );
        assert_eq!(
            request(&state, Some("2"), Read::Member("3")),
            Err(Block::Invalid)
        );
        assert_eq!(
            request(&state, Some("1"), Read::Member("4")),
            Err(Block::Invalid)
        );
        assert_eq!(
            request(&state, Some("1"), Read::Member("3")),
            Ok(Request {
                exchange: Some(Exchange::Refresh),
                identify: true,
                target: Listing::Member("3")
            })
        );
        state.connections = true;
        state.renew_in_us = Some(1);
        assert_eq!(
            request(&state, Some("1"), Read::Connections),
            Ok(Request {
                exchange: None,
                identify: false,
                target: Listing::Connections
            })
        );
        assert_eq!(
            request(&state, Some("1"), Read::Refresh),
            Ok(Request {
                exchange: None,
                identify: true,
                target: Listing::Guilds
            })
        );
        assert_eq!(
            request(&state, Some("1"), Read::Authorization),
            Ok(Request {
                exchange: None,
                identify: false,
                target: Listing::Authorization
            })
        );
        state.retry_in_us = 1;
        assert_eq!(
            request(&state, Some("1"), Read::Refresh),
            Err(Block::RateLimited)
        );
    }

    #[test]
    fn renewal_is_bound_to_person_application_and_consent() {
        let first = Session {
            id: "1",
            application: "100000000000000001",
            username: "someone",
            connections: false,
        };
        let second = Session {
            id: "2",
            connections: true,
            ..first
        };
        let saved = [first, second];
        let renew = |next| {
            session_plan(
                &saved,
                SessionEdit::Renew {
                    expected: "1",
                    next,
                },
            )
        };
        assert_eq!(
            renew(Session {
                username: "renamed",
                ..first
            }),
            Some(vec![None, Some(1)])
        );
        assert!(
            renew(Session {
                connections: true,
                ..first
            })
            .is_none()
        );
        assert!(
            renew(Session {
                application: "100000000000000002",
                ..first
            })
            .is_none()
        );
        assert!(renew(second).is_none());
        assert_eq!(
            session_plan(&saved, SessionEdit::Forget("1")),
            Some(vec![Some(1)])
        );
        assert!(session_plan(&saved, SessionEdit::Forget("3")).is_none());
        assert!(session_plan(&[first, first], SessionEdit::Open).is_none());
        assert_eq!(
            session_plan(&saved, SessionEdit::Authorize(second)),
            Some(vec![None, Some(0)])
        );
        assert!(
            session_plan(
                &[],
                SessionEdit::Authorize(Session {
                    application: "123",
                    ..first
                })
            )
            .is_none()
        );
    }

    fn guild(id: &'static str, name: &'static str) -> Guild<'static> {
        Guild {
            id,
            name,
            icon: None,
            banner: None,
            owner: false,
            permissions: 0,
            members: None,
            online: None,
            verified: false,
            community: false,
        }
    }

    #[test]
    fn a_new_consent_matches_the_saved_user_app_and_reviewed_scope() {
        let user = Session {
            id: "1",
            username: "one",
            application: "100000000000000001",
            connections: false,
        };
        let second = Session { id: "2", ..user };
        let next = Session {
            username: "renamed",
            connections: true,
            ..user
        };
        let save = |connections, next| {
            session_plan(
                &[second, user],
                SessionEdit::Reauthorize {
                    expected: "1",
                    next,
                    connections,
                },
            )
        };
        assert_eq!(save(true, next), Some(vec![Some(0), None]));
        assert!(save(false, next).is_none());
        assert!(save(true, Session { id: "2", ..next }).is_none());
        assert!(
            save(
                true,
                Session {
                    application: "100000000000000002",
                    ..next
                }
            )
            .is_none()
        );
        assert!(
            session_plan(
                &[user],
                SessionEdit::Renew {
                    expected: "1",
                    next
                }
            )
            .is_none()
        );
    }

    #[test]
    fn preview_images_are_static_and_bounded() {
        let hash = "a_0123456789abcdef0123456789abcdef";
        assert_eq!(
            picture_path(Picture::Avatar, "1", Some(hash)),
            Some(format!("/avatars/1/{hash}.png"))
        );
        assert_eq!(
            picture_path(Picture::MemberAvatar { guild: "9" }, "1", Some(hash)),
            Some(format!("/guilds/9/users/1/avatars/{hash}.png"))
        );
        assert!(picture_path(Picture::MemberAvatar { guild: "../9" }, "1", Some(hash)).is_none());
        assert!(picture_path(Picture::GuildIcon, "1", None).is_none());
        assert!(picture_path(Picture::GuildIcon, "../1", Some(hash)).is_none());
        for raw in [
            "../icons",
            "https://example.test",
            "abc",
            "0123456789abcdef0123456789abcde/",
        ] {
            assert!(picture_path(Picture::Avatar, "1", Some(raw)).is_none());
        }
        let mut header = *b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\0\0\0\x80\0\0\0\x80";
        assert!(picture_header(131072, &header));
        assert!(!picture_header(131073, &header));
        header[23] = 129;
        assert!(!picture_header(1024, &header));
        header[23] = 64;
        header[19] = 0;
        assert!(!picture_header(1024, &header));
    }

    #[test]
    fn authorize_and_admit_one_bound_response_without_the_code() {
        let state = "a".repeat(43);
        let challenge = "b".repeat(43);
        let app = "100000000000000001";
        assert!(sign_in(app, &state, &state, false).is_none());
        assert!(sign_in("1", &challenge, &state, false).is_none());
        for links in [false, true] {
            let scope = sign_in(app, &challenge, &state, links).unwrap();
            assert!(grant(links, "Bearer", &scope, 60).is_some());
        }
        let valid = || Redirect {
            state: &state,
            issuer: "https://discord.com",
            code_length: Some(32),
            error: false,
            duplicate: false,
            implicit: false,
        };
        assert_eq!(admit(&state, valid()), Admission::Exchange);
        assert_eq!(admit(&challenge, valid()), Admission::Ignore);
        assert_eq!(
            admit(
                &state,
                Redirect {
                    error: true,
                    code_length: None,
                    ..valid()
                }
            ),
            Admission::Denied
        );
        for reply in [
            Redirect {
                error: true,
                ..valid()
            },
            Redirect {
                duplicate: true,
                ..valid()
            },
            Redirect {
                implicit: true,
                ..valid()
            },
            Redirect {
                issuer: "https://example.test",
                ..valid()
            },
            Redirect {
                code_length: Some(2049),
                ..valid()
            },
        ] {
            assert_eq!(admit(&state, reply), Admission::Ignore);
        }
    }

    #[test]
    fn admission_requires_the_exact_consent_and_a_positive_lifetime() {
        let scopes = "guilds.members.read identify guilds";
        let extra = format!("{scopes} connections");
        let limited = grant(false, "Bearer", scopes, 3600).unwrap();
        assert_eq!(limited.renew_after_seconds, 3570);
        assert!(!limited.connections);
        let full = grant(true, "bearer", &extra, 10).unwrap();
        assert_eq!(full.renew_after_seconds, 5);
        assert!(full.connections);
        assert!(grant(true, "Bearer", scopes, 3600).is_none());
        for invalid in [
            extra,
            "identify guilds".into(),
            format!("{scopes} guilds"),
            format!("{scopes} bot"),
        ] {
            assert!(grant(false, "Bearer", &invalid, 3600).is_none());
        }
        assert!(grant(false, "Bot", scopes, 3600).is_none());
        assert!(grant(false, "Bearer", scopes, 0).is_none());
        assert!(grant(false, "Bearer", scopes, u64::MAX).is_none());
    }

    #[test]
    fn refusal_codes_are_exact_and_never_relax_a_rejected_grant() {
        for exchange in [false, true] {
            assert_eq!(oauth_issue("invalid_client", exchange), Some("application"));
            assert_eq!(oauth_issue("invalid_scope", exchange), Some("scope"));
            assert_eq!(oauth_issue("invalid_grant", exchange), Some("expired"));
            for value in ["invalid_scope detail", "Access_Denied", "", "private"] {
                assert_eq!(oauth_issue(value, exchange), None);
            }
        }
        assert_eq!(oauth_issue("access_denied", false), Some("denied"));
        assert_eq!(
            oauth_issue("temporarily_unavailable", false),
            Some("unavailable")
        );
        assert_eq!(oauth_issue("temporarily_unavailable", true), None);
    }

    #[test]
    fn directory_completion_is_bounded_by_the_initial_exchange_and_grant() {
        let delay = |error, elapsed, renew, retry| continuation_us(error, elapsed, renew, retry);
        assert_eq!(
            delay("readTimeout", 30_000_000, 300_000_000, 0),
            Some(150_000_000)
        );
        assert_eq!(delay("unavailable", 0, 10_000_000, 0), Some(10_000_000));
        assert_eq!(
            delay("rateLimited", 0, 20_000_000, 15_000_000),
            Some(20_000_000)
        );
        for error in [
            "denied",
            "invalid",
            "cancelled",
            "expired",
            "offline",
            "storage",
            "rateLimited",
        ] {
            assert_eq!(delay(error, 0, 20_000_000, 0), None);
        }
        assert_eq!(delay("unavailable", 181_000_000, 200_000_000, 0), None);
        assert_eq!(delay("unavailable", 0, -1, 0), None);
        assert_eq!(delay("rateLimited", 0, 20_000_000, 19_000_000), None);
    }

    #[test]
    fn retry_and_session_decisions() {
        let delay = |header, body| failure(429, false, header, body);
        assert_eq!(delay(Some(2.0), Some(2.1)), Failure::Limited(3));
        assert_eq!(delay(Some(2.0), Some(1.0)), Failure::Limited(2));
        assert_eq!(delay(None, Some(0.0)), Failure::Limited(1));
        assert_eq!(delay(None, Some(-1.0)), Failure::Limited(60));
        assert_eq!(delay(None, Some(f64::NAN)), Failure::Limited(60));
        assert_eq!(delay(Some(1e8), None), Failure::Limited(86400));
        assert_eq!(failure(400, true, None, None), Failure::Expired);
        assert_eq!(failure(400, false, None, None), Failure::Unavailable);
        assert_eq!(failure(401, false, None, None), Failure::Expired);
        assert_eq!(failure(403, false, None, None), Failure::Denied);
    }

    #[test]
    fn profile_uses_only_public_badges_and_visible_tags_for_current_guilds() {
        let me = directory(None, "1", "handle", None, false, vec![guild("3", "server")]).unwrap();
        assert_eq!(
            me.server_tag(true, Some("3"), Some("TAG")),
            Some(("3", "TAG"))
        );
        assert!(me.server_tag(false, Some("3"), Some("TAG")).is_none());
        assert!(me.server_tag(true, Some("4"), Some("TAG")).is_none());
        assert!(me.server_tag(true, Some("3"), Some("LONG!")).is_none());
        assert!(me.server_tag(true, Some("3"), None).is_none());
        assert_eq!(created_at_ms("4194304"), Some(1_420_070_400_001));
        assert_eq!(created_at_ms("01"), None);
        let flags = (1 << 10) | (1 << 16) | (1 << 6) | (1 << 63);
        assert_eq!(public_badges(flags), ["bravery"]);
    }

    #[test]
    fn offline_lists_bind_to_one_person_and_exclude_duplicate_servers() {
        let row = || SavedServer {
            id: "1",
            name: " Mezzanine ",
        };
        let list = saved_servers(
            "2",
            "2",
            100,
            vec![
                row(),
                SavedServer {
                    id: "3",
                    name: "alpha",
                },
            ],
        )
        .unwrap();
        assert_eq!(list[0].name, "alpha");
        assert_eq!(list[1].name, "Mezzanine");
        assert!(saved_servers("2", "3", 100, vec![row()]).is_none());
        assert!(saved_servers("2", "2", 0, vec![row()]).is_none());
        assert!(saved_servers("2", "2", 100, vec![row(), row()]).is_none());
    }

    #[test]
    fn server_queries_preserve_favorites_and_distinguish_unknown_population() {
        let mut rows = [
            guild("21", "Birch"),
            guild("35", "Elm"),
            guild("42", "Maple"),
            guild("8", "Ёж"),
        ];
        rows[0].members = Some(0);
        rows[1].members = Some(2);
        rows[3].members = Some(100);
        rows[1].permissions = 1 << 4;
        rows[2].owner = true;
        rows[3].community = true;
        let query = || ServerQuery {
            group: ServerGroup::Any,
            order: ServerOrder::Name,
            managed: false,
            favorites_only: false,
            privilege: None,
        };
        let run = |q| find_servers("1", "1", &rows, &["21"], q).unwrap();
        assert_eq!(
            run(ServerQuery {
                order: ServerOrder::Members,
                ..query()
            }),
            [0, 3, 1, 2]
        );
        assert_eq!(
            run(ServerQuery {
                order: ServerOrder::Newest,
                ..query()
            }),
            [0, 2, 1, 3]
        );
        assert_eq!(
            run(ServerQuery {
                group: ServerGroup::Community,
                ..query()
            }),
            [3]
        );
        assert_eq!(
            run(ServerQuery {
                group: ServerGroup::Owner,
                ..query()
            }),
            [2]
        );
        assert_eq!(
            run(ServerQuery {
                privilege: Some("manageChannels"),
                ..query()
            }),
            [1, 2]
        );
        assert_eq!(
            run(ServerQuery {
                managed: true,
                ..query()
            }),
            [2]
        );
        assert_eq!(
            run(ServerQuery {
                favorites_only: true,
                ..query()
            }),
            [0]
        );
        assert!(find_servers("1", "2", &rows, &[], query()).is_none());
        assert!(find_servers("1", "1", &rows, &["9"], query()).is_none());
    }

    #[test]
    fn favorites_follow_one_account_across_refresh_and_keep_natural_order() {
        use FavoriteEdit::*;
        let rows = ["10", "20", "30", "40"];
        let favorites = ["30", "20"];
        let apply = |edit| favorite_servers("1", "1", &rows, &favorites, edit).unwrap();
        assert_eq!(
            apply(Open),
            FavoriteServers {
                order: vec![2, 1, 0, 3],
                count: 2
            }
        );
        assert_eq!(
            apply(Set {
                guild: "40",
                enabled: true
            })
            .order,
            [3, 2, 1, 0]
        );
        assert_eq!(
            apply(Set {
                guild: "30",
                enabled: false
            })
            .order,
            [1, 0, 2, 3]
        );
        assert_eq!(
            apply(Set {
                guild: "20",
                enabled: true
            }),
            apply(Open)
        );
        assert_eq!(
            favorite_servers("1", "1", &["40", "20"], &favorites, Refresh),
            Some(FavoriteServers {
                order: vec![1, 0],
                count: 1
            })
        );
        assert!(favorite_servers("1", "1", &rows[..2], &favorites, Open).is_none());
        assert!(favorite_servers("1", "2", &rows, &favorites, Refresh).is_none());
        assert!(favorite_servers("1", "1", &rows, &["10", "10"], Refresh).is_none());
        assert!(favorite_servers("1", "1", &rows, &["01"], Refresh).is_none());
        assert!(
            favorite_servers(
                "1",
                "1",
                &rows,
                &favorites,
                Set {
                    guild: "2",
                    enabled: true
                }
            )
            .is_none()
        );
        assert!(favorite_servers("1", "1", &["10", "10"], &[], Open).is_none());
    }

    #[test]
    fn server_changes_compare_ids_and_display_names_inside_one_account() {
        let row = |id, name| SavedServer { id, name };
        let old = || vec![row("5", "Elm"), row("2", "Maple"), row("7", "Oak")];
        let now = || vec![row("7", "oak"), row("8", "Elm"), row("2", " Maple ")];
        assert_eq!(
            server_changes("1", "1", old(), "1", now()),
            Some(ServerChanges {
                added: vec![1],
                renamed: vec![(2, 0)],
                absent: vec![0],
            })
        );
        assert_eq!(
            server_changes("1", "1", old(), "1", old()),
            Some(ServerChanges::default())
        );
        assert!(server_changes("1", "3", old(), "1", now()).is_none());
        assert!(server_changes("1", "1", old(), "3", now()).is_none());
        let bad = || vec![row("9", "Oak"), row("9", "Elm")];
        assert!(server_changes("1", "1", bad(), "1", now()).is_none());
        assert!(server_changes("1", "1", old(), "1", bad()).is_none());
    }

    #[test]
    fn one_user_per_directory_and_one_entry_per_guild() {
        let project =
            |expected, bot, guilds| directory(expected, "1", "handle", Some("  "), bot, guilds);
        assert!(project(Some("2"), false, vec![]).is_none());
        assert!(project(None, true, vec![]).is_none());
        assert!(project(None, false, vec![guild("3", "a"), guild("3", "b")]).is_none());
        let current = project(
            Some("1"),
            false,
            vec![guild("4", "Zoo"), guild("3", " apple ")],
        )
        .unwrap();
        assert_eq!(current.guilds[0].name, "apple");
        assert_eq!(current.display, "handle");
        assert!(project(Some("1"), false, vec![]).unwrap().guilds.is_empty());
    }

    #[test]
    fn linked_accounts_keep_providers_distinct_and_hide_unrecognized_visibility() {
        let row = Connection {
            provider: "github",
            id: "shared",
            name: "work",
            verified: true,
            revoked: false,
            visibility: 9,
            friend_sync: Some(true),
            activity: Some(false),
        };
        let other = Connection {
            provider: "steam",
            revoked: true,
            visibility: 1,
            ..row
        };
        let links = connections("1", &[other, row]).unwrap();
        assert_eq!(links[0].provider, "github");
        assert!(links[0].public.is_none() && links[0].verified);
        assert_eq!(links[0].friend_sync, Some(true));
        assert_eq!(links[0].activity, Some(false));
        assert!(links[1].public == Some(true) && links[1].revoked && !links[1].verified);
        assert!(links[1].friend_sync.is_none() && links[1].activity.is_none());
        assert!(connections("1", &[row, row]).is_none());
        assert!(connections("1", &[row; MAX_CONNECTIONS + 1]).is_none());
    }

    #[test]
    fn only_listed_server_privileges_are_projected() {
        let mut row = guild("3", "server");
        assert_eq!(row.privileges().count(), 0);
        row.permissions =
            permission_bits(&((1u128 << 99) + (1u128 << 40) + 2).to_string()).unwrap();
        assert_eq!(row.role(), Role::Member);
        assert_eq!(
            row.privileges().collect::<Vec<_>>(),
            ["timeoutMembers", "kickMembers"]
        );
        row.permissions = 32;
        assert_eq!(row.privileges().collect::<Vec<_>>(), ["manageServer"]);
        row.permissions = 8;
        assert_eq!(row.privileges().count(), PRIVILEGES.len());
        row.permissions = 0;
        row.owner = true;
        assert_eq!(row.privileges().count(), PRIVILEGES.len());
        for malformed in ["", "+8", "-1", "1.5", " 4", "0x4", &"8".repeat(81)] {
            assert!(permission_bits(malformed).is_none());
        }
    }

    #[test]
    fn image_paths_bind_the_owner_and_guild_to_bounded_static_renditions() {
        let hash = "a_0123456789abcdef0123456789abcdef";
        for (prefix, guild, kind) in [
            ("/avatars/1", None, Rendition::Icon),
            ("/banners/1", None, Rendition::Banner),
            ("/icons/2", Some("2"), Rendition::Icon),
            ("/banners/2", Some("2"), Rendition::Banner),
            ("/guilds/2/users/1/avatars", Some("2"), Rendition::Icon),
            ("/guilds/2/users/1/banners", Some("2"), Rendition::Banner),
        ] {
            let path = format!("{prefix}/{hash}.png");
            assert_eq!(Rendition::for_path("1", guild, &path), Some(kind));
            for raw in [
                format!("{path}?size=4096"),
                format!("{prefix}/../{hash}.png"),
                format!("https://example.org{path}"),
                format!("{prefix}/{hash}.gif"),
            ] {
                assert!(Rendition::for_path("1", guild, &raw).is_none());
            }
            if guild.is_some() {
                assert!(Rendition::for_path("1", Some("3"), &path).is_none());
            }
            if guild.is_none() || prefix.starts_with("/guilds/") {
                assert!(Rendition::for_path("3", guild, &path).is_none());
            }
        }
        let mut header = *b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\0\0\x02\0\0\0\0\x80";
        assert!(Rendition::Banner.accepts(512 * 1024, &header));
        assert!(!Rendition::Icon.accepts(1000, &header));
        assert!(!Rendition::Banner.accepts(512 * 1024 + 1, &header));
        header[19] = 1;
        assert!(!Rendition::Banner.accepts(1000, &header));
    }

    #[test]
    fn only_a_bare_code_or_plain_official_invite_link_is_accepted() {
        for prefix in [
            "",
            "https://discord.gg/",
            "discord.gg/",
            "https://discord.com/invite/",
            "discord.com/invite/",
        ] {
            assert_eq!(
                invite_code(&format!(" {prefix}abc123-_ ")),
                Some("abc123-_")
            );
        }
        for raw in [
            "",
            " ",
            "a b",
            "a\tb",
            "二",
            "https://discord.gg/",
            "http://discord.gg/a",
            "https://discord.gg.other/a",
            "https://discord.gg@other/a",
            "https://discord.gg/a/b",
            "discord.gg/a?event=2",
            "discord.gg/a#b",
            "discord.gg/a%2Fb",
            "..",
            &"x".repeat(65),
        ] {
            assert_eq!(invite_code(raw), None);
        }
    }

    #[test]
    fn recent_member_reader_drops_expired_rows_without_refreshing_their_age() {
        let saved = [("3", 3), ("4", 1), ("5", 120_002), ("6", 2)];
        let view = checked_members("1", "1", 120_001, &saved).unwrap();
        assert_eq!(view.order, [Some(0), Some(3)]);
        assert_eq!(view.expires_ms, Some(1));
        let next = checked_members("1", "1", 120_002, &saved[..2]).unwrap();
        assert_eq!(next.order, [Some(0)]);
        assert_eq!(next.expires_ms, Some(1));
        assert_eq!(
            checked_members("1", "1", 120_003, &saved[..2])
                .unwrap()
                .expires_ms,
            None
        );
        assert!(checked_members("1", "2", 120_001, &saved).is_none());
    }

    #[test]
    fn member_views_bound_recency_age_and_owner() {
        let saved = [("3", 1), ("4", 2), ("5", 120_002)];
        let view = |owner, guild, insert| member_views("1", owner, guild, 120_001, &saved, insert);
        assert!(view("2", "4", false).is_none());
        assert!(view("1", "invalid", true).is_none());
        assert_eq!(view("1", "4", false), Some(vec![Some(1)]));
        assert_eq!(view("1", "4", true), Some(vec![None]));
        assert_eq!(view("1", "3", true), Some(vec![None, Some(1)]));
        let ids = (1..=MAX_MEMBER_VIEWS + 1)
            .map(|id| id.to_string())
            .collect::<Vec<_>>();
        let mut rows = ids.iter().map(|id| (id.as_str(), 2)).collect::<Vec<_>>();
        let lookup = |rows, guild, insert| member_views("1", "1", guild, 3, rows, insert);
        assert!(lookup(&rows, "2", false).is_none());
        let touched = lookup(&rows[..32], "32", false).unwrap();
        assert_eq!(touched[0], Some(31));
        assert_eq!(touched[1], Some(0));
        let replaced = lookup(&rows[..32], "33", true).unwrap();
        assert_eq!(replaced[0], None);
        assert_eq!(replaced.len(), MAX_MEMBER_VIEWS);
        assert!(!replaced.contains(&Some(31)));
        rows[0] = rows[1];
        assert!(member_views("1", "1", "2", 3, &rows[..32], true).is_none());
    }

    #[test]
    fn member_status_is_first_person_and_resolves_overlapping_progress() {
        assert!(membership_status((1 << 9) | (1 << 63), false, false).is_empty());
        assert_eq!(
            membership_status((1 << 3) | (1 << 5), true, false),
            ["muted", "onboarding", "guideStarted"]
        );
        assert_eq!(
            membership_status(u64::MAX, false, true),
            [
                "voiceGuest",
                "nameBlocked",
                "tagBlocked",
                "deafened",
                "onboarded",
                "guideComplete",
                "verificationExempt",
                "rejoined"
            ]
        );
    }

    #[test]
    fn role_summary_and_member_identity() {
        let mut row = guild("3", "server");
        for (permissions, role) in [
            (0, Role::Member),
            (32, Role::Manager),
            (40, Role::Administrator),
        ] {
            row.permissions = permissions;
            assert_eq!(row.role(), role);
        }
        row.owner = true;
        assert_eq!(row.role(), Role::Owner);
        assert!(membership("1", Some("2"), "3", None, &[]).is_none());
        let me = membership("1", Some("1"), "3", Some("Nick"), &["3", "4", "4", "5"]).unwrap();
        assert_eq!(me.role_count, 2);
        assert_eq!(me.nickname, Some("Nick"));
        for bad in ["", "0", "01", "+1", "1/2", "18446744073709551616"] {
            assert!(snowflake(bad).is_none());
        }
    }
}
