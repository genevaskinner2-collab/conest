//! Personal Discord directory policy. Operates on profile and server data
//! only. OAuth credentials and the bot carrier never enter this module.

use std::collections::HashSet;

pub const MAX_GUILDS: usize = 200;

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
/// integrations, synchronization settings or account IDs into the view.
pub const MAX_CONNECTIONS: usize = 128;

#[derive(Clone, Copy)]
pub struct Connection<'a> {
    pub provider: &'a str,
    pub id: &'a str,
    pub name: &'a str,
    pub verified: bool,
    pub revoked: bool,
    pub visibility: u64,
}

pub struct LinkedAccount<'a> {
    pub provider: &'a str,
    pub name: &'a str,
    pub verified: bool,
    pub revoked: bool,
    pub public: bool,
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
            public: row.visibility == 1,
        });
    }
    accounts.sort_by_cached_key(|c| (c.provider, c.name.to_lowercase()));
    Some(accounts)
}

#[cfg(test)]
mod tests {
    use super::*;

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
        };
        let other = Connection {
            provider: "steam",
            revoked: true,
            visibility: 1,
            ..row
        };
        let links = connections("1", &[other, row]).unwrap();
        assert_eq!(links[0].provider, "github");
        assert!(!links[0].public && links[0].verified);
        assert!(links[1].public && links[1].revoked && !links[1].verified);
        assert!(connections("1", &[row, row]).is_none());
        assert!(connections("1", &[row; MAX_CONNECTIONS + 1]).is_none());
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
