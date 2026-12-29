//! An explicit room join accepts a Matrix room ID or alias, never a URL.
use matrix_sdk::ruma::{OwnedRoomAliasId, OwnedRoomId, OwnedServerName};

pub enum Address {
    Alias(OwnedRoomAliasId),
    Id(OwnedRoomId),
}

impl Address {
    pub fn parse(value: &str) -> Option<Self> {
        let value = value.trim();
        if !(2..=255).contains(&value.len())
            || value.chars().any(|c| c.is_control() || c.is_whitespace())
            || value.as_bytes()[1] == b':'
        {
            return None;
        }
        match value.as_bytes()[0] {
            b'#' => Some(Self::Alias(value.parse().ok()?)),
            b'!' => {
                let id: OwnedRoomId = value.parse().ok()?;
                // Older IDs have a server suffix. New room IDs are opaque.
                if value.contains(':') && id.server_name().is_none() {
                    return None;
                }
                Some(Self::Id(id))
            }
            _ => None,
        }
    }
}

/// Keep directory recommendations in order, and avoid sending an unbounded
/// query string. A legacy ID's server is useful for a direct paste.
pub fn routes(id: &OwnedRoomId, via: Vec<OwnedServerName>) -> Vec<OwnedServerName> {
    let mut servers = Vec::new();
    for host in via {
        if !servers.contains(&host) {
            servers.push(host);
            if servers.len() == 3 {
                break;
            }
        }
    }
    if servers.is_empty()
        && let Some(server) = id.server_name()
    {
        servers.push(server.to_owned());
    }
    servers
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accept_explicit_aliases_and_both_room_id_formats() {
        assert!(matches!(
            Address::parse(" #room:example.org "),
            Some(Address::Alias(_))
        ));
        for id in ["!A1b:example.org", "!A1b:example.org:8448", "!opaque"] {
            assert!(matches!(Address::parse(id), Some(Address::Id(_))));
        }
        for invalid in [
            "",
            "!",
            "#",
            "!:",
            "!room:",
            "#:example.org",
            "#missing",
            "#wrong:example.org/path",
            "!room:example.org/path",
            "@me:example.org",
            "#a b:example.org",
            "https://matrix.to/#/#room:example.org",
        ] {
            assert!(Address::parse(invalid).is_none(), "{invalid:?}");
        }
        assert!(Address::parse(&format!("!{}", "z".repeat(255))).is_none());
    }

    #[test]
    fn prefer_distinct_resolution_servers_and_handle_opaque_ids() {
        let id = "!room:example.org".parse().unwrap();
        let via = ["a", "a", "b", "c", "d"].map(|s| s.parse().unwrap());
        let advice = routes(&id, via.to_vec());
        assert_eq!(
            advice.iter().map(|n| n.as_str()).collect::<Vec<_>>(),
            ["a", "b", "c"]
        );
        assert_eq!(routes(&id, vec![])[0].as_str(), "example.org");
        assert!(routes(&"!opaque".parse().unwrap(), vec![]).is_empty());
    }
}
