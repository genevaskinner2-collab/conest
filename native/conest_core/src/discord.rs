//! Personal Discord directory and access policy. Credentials and the bot
//! carrier never enter this module.

use std::collections::{HashMap, HashSet};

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
        SessionEdit::Renew { expected, next } => {
            let index = find(expected)?;
            let previous = saved[index];
            if !next.valid()
                || next.id != expected
                || next.application != previous.application
                || next.connections != previous.connections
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
    if application.len() < 15
        || snowflake(application).is_none()
        || !nonce(challenge)
        || !nonce(state)
        || state == challenge
    {
        return None;
    }
    Some(requested_scopes(links).join(" "))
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

pub struct Guild<'a> {
    pub id: &'a str,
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
            owner: false,
            permissions: 0,
            members: None,
            online: None,
            verified: false,
            community: false,
        }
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
