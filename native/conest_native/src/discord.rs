//! Bounded projection of the OAuth user's own profile and server directory.
//! Access decisions use status and non-secret metadata only.

mod export;
mod http;

use conest_core::discord::{self, Failure, Guild, Role};
use serde_json::{Value, json};

const MAX_INPUT: usize = 2 * 1024 * 1024;
const MAX_OUTPUT: usize = 256 * 1024;

fn count(value: &Value) -> Option<u32> {
    u32::try_from(value.as_u64()?).ok()
}

/// Project only the reviewed server. A friend, group, stream or app
/// invite has different effects when opened and needs a different review.
fn server_invite(code: &str, data: &Value) -> Option<Value> {
    if discord::invite_code(code)? != code
        || data["code"].as_str()? != code
        || data["type"].as_u64()? != 0
        || [
            "target_type",
            "target_user",
            "target_application",
            "guild_scheduled_event",
        ]
        .iter()
        .any(|key| !data[*key].is_null())
    {
        return None;
    }
    let guild = &data["guild"];
    let id = guild["id"].as_str()?;
    discord::snowflake(id)?;
    let name = discord::label(guild["name"].as_str()?)?;
    let channel = match data.get("channel")? {
        Value::Null => None,
        row => {
            discord::snowflake(row["id"].as_str()?)?;
            Some(discord::label(row["name"].as_str()?)?)
        }
    };
    let expires = match data.get("expires_at")? {
        Value::Null => None,
        value => Some(value.as_str().filter(|s| s.len() <= 48)?),
    };
    let flags = match data.get("flags") {
        Some(flags) => flags.as_u64()?,
        None => 0,
    };
    Some(json!({
        "guildId":id, "guildName":name, "channel":channel, "expires":expires, "guest":flags & 1 != 0,
        "members":count(&data["approximate_member_count"]), "online":count(&data["approximate_presence_count"])
    }))
}

fn guild(data: &Value) -> Option<Guild<'_>> {
    let permissions = discord::permission_bits(data["permissions"].as_str()?)?;
    let features = data["features"].as_array();
    let has = |feature: &str| {
        features.is_some_and(|list| list.iter().any(|f| f.as_str() == Some(feature)))
    };
    Some(Guild {
        id: data["id"].as_str()?,
        icon: data["icon"].as_str(),
        banner: data["banner"].as_str(),
        name: data["name"].as_str()?,
        owner: data["owner"].as_bool()?,
        permissions,
        members: count(&data["approximate_member_count"]),
        online: count(&data["approximate_presence_count"]),
        community: has("COMMUNITY"),
        verified: has("VERIFIED"),
    })
}

fn session(row: &Value) -> Option<discord::Session<'_>> {
    Some(discord::Session {
        id: row["id"].as_str()?,
        username: row["username"].as_str()?,
        application: row["application"].as_str()?,
        connections: row["connections"].as_bool()?,
    })
}

fn request(data: &Value, expected: Option<&str>) -> Option<Value> {
    use discord::{Access, Block, Exchange, Listing, Read};
    let action = match data["read"].as_str()? {
        "authorize" => Read::Authorize,
        "resume" => Read::Resume,
        "refresh" => Read::Refresh,
        "connections" => Read::Connections,
        "authorization" => Read::Authorization,
        "member" => Read::Member(data["guild"].as_str()?),
        _ => return None,
    };
    let guilds = data["guilds"].as_array()?;
    if guilds.len() > discord::MAX_GUILDS {
        return None;
    }
    let guilds = guilds
        .iter()
        .map(Value::as_str)
        .collect::<Option<Vec<_>>>()?;
    let access = Access {
        owner: match &data["owner"] {
            Value::Null => None,
            row => Some(row.as_str()?),
        },
        connections: data["connections"].as_bool()?,
        can_refresh: data["renewable"].as_bool()?,
        renew_in_us: match &data["renewIn"] {
            Value::Null => None,
            row => Some(row.as_i64()?),
        },
        retry_in_us: data["retryIn"].as_i64()?,
        guilds: &guilds,
    };
    Some(match discord::request(&access, expected, action) {
        Err(block) => json!({"error":match block{
            Block::Invalid=>"invalid",Block::Expired=>"expired",Block::RateLimited=>"rateLimited",Block::Denied=>"denied"
        }}),
        Ok(plan) => {
            const ME: &str = "/api/v10/users/@me";
            let exchange = plan.exchange.map(|kind| match kind {
                Exchange::AuthorizationCode => "authorization_code",
                Exchange::Refresh => "refresh_token",
            });
            let path = match plan.target {
                Listing::Guilds => format!("{ME}/guilds"),
                Listing::Connections => format!("{ME}/connections"),
                Listing::Authorization => "/api/v10/oauth2/@me".to_owned(),
                Listing::Member(guild) => format!("{ME}/guilds/{guild}/member"),
            };
            let query = (plan.target == Listing::Guilds)
                .then(|| json!({"with_counts":"true","limit":discord::MAX_GUILDS.to_string()}));
            json!({"exchange":exchange,"identify":plan.identify.then_some(ME),"path":path,"query":query})
        }
    })
}

fn automated(profile: &Value) -> bool {
    ["bot", "system"]
        .iter()
        .any(|&key| profile.get(key).is_some_and(|v| v.as_bool() != Some(false)))
}

fn servers(value: &Value) -> Option<Vec<discord::SavedServer<'_>>> {
    let rows = value.as_array()?;
    if rows.len() > discord::MAX_GUILDS {
        return None;
    }
    rows.iter()
        .map(|row| {
            Some(discord::SavedServer {
                id: row["id"].as_str()?,
                name: row["name"].as_str()?,
            })
        })
        .collect()
}

fn server_query(data: &Value, expected: &str) -> Option<Value> {
    use discord::{ServerGroup, ServerOrder, ServerQuery};
    let rows = data["servers"].as_array()?;
    let ids = data["favorites"].as_array()?;
    if rows.len() > discord::MAX_GUILDS || ids.len() > discord::MAX_GUILDS {
        return None;
    }
    let favorites = ids.iter().map(Value::as_str).collect::<Option<Vec<_>>>()?;
    let guilds = rows
        .iter()
        .map(|row| {
            let [id, name, owner, bits, members, online, community, verified] =
                row.as_array()?.as_slice()
            else {
                return None;
            };
            let name = name.as_str()?;
            Some(Guild {
                id: id.as_str()?,
                name: discord::label(name)?,
                owner: owner.as_bool()?,
                permissions: discord::permission_bits(bits.as_str()?)?,
                members: count(members),
                online: count(online),
                community: community.as_bool()?,
                verified: verified.as_bool()?,
                icon: None,
                banner: None,
            })
        })
        .collect::<Option<Vec<_>>>()?;
    let query = ServerQuery {
        group: match data["group"].as_str()? {
            "any" => ServerGroup::Any,
            "owner" => ServerGroup::Owner,
            "administrator" => ServerGroup::Administrator,
            "community" => ServerGroup::Community,
            "verified" => ServerGroup::Verified,
            _ => return None,
        },
        order: match data["order"].as_str()? {
            "name" => ServerOrder::Name,
            "newest" => ServerOrder::Newest,
            "members" => ServerOrder::Members,
            "online" => ServerOrder::Online,
            _ => return None,
        },
        managed: data["managed"].as_bool()?,
        favorites_only: data["favoritesOnly"].as_bool()?,
        privilege: match data.get("privilege") {
            None | Some(Value::Null) => None,
            Some(key) => Some(key.as_str()?),
        },
    };
    let order = discord::find_servers(
        expected,
        data["owner"].as_str()?,
        &guilds,
        &favorites,
        query,
    )?;
    Some(json!({"order":order}))
}

fn project(data: &Value) -> Option<Value> {
    let expected = match data.get("expected") {
        None | Some(Value::Null) => None,
        Some(id) => Some(id.as_str()?),
    };
    match data["kind"].as_str()? {
        "capabilities" => Some(json!({
            "version":1,
            "features":["directory","grant","connections","sessions","request","badges","appearance","sharing","offline","favorites","serverQuery","memberCache","changes","pictures","reauthorize","authorization","browser","privileges","nativeHttp","localExport","oauthRecovery","completeSignIn","membershipStatus","memberAvatar","memberChecks","serverInvite","nativePictures","channelPosting","channelReactions"]
        })),
        "inviteLink" => Some(json!({"code":discord::invite_code(data["raw"].as_str()?)?})),
        "serverInvite" => server_invite(data["code"].as_str()?, &data["invite"]),
        "completeSignIn" => Some(json!({
            "remaining":discord::continuation_us(
                data["error"].as_str()?,data["elapsed"].as_u64()?,
                data["renewIn"].as_i64()?, data["retryIn"].as_i64()?,
            )
        })),
        "oauthIssue" => Some(json!({
            "issue": discord::oauth_issue(data["code"].as_str()?,data["exchange"].as_bool()?)
        })),
        kind @ ("browser" | "channelBrowser") => {
            let application = data["application"].as_str()?;
            let challenge = data["challenge"].as_str()?;
            let state = data["state"].as_str()?;
            let connections = data["connections"].as_bool()?;
            let scope = match kind {
                "browser" => discord::sign_in(application, challenge, state, connections)?,
                _ if !connections => {
                    discord::channel_sign_in(application, challenge, state)?.into()
                }
                _ => return None,
            };
            Some(json!({
              "client_id":application,"response_type":"code","prompt":"consent",
              "scope":scope,"state":state,"code_challenge":challenge,"code_challenge_method":"S256"
            }))
        }
        "redirect" => {
            let result = discord::admit(
                data["issued"].as_str()?,
                discord::Redirect {
                    state: data["state"].as_str()?,
                    issuer: data["issuer"].as_str()?,
                    code_length: match data.get("codeLength")? {
                        Value::Null => None,
                        value => Some(value.as_u64()?),
                    },
                    error: data["error"].as_bool()?,
                    duplicate: data["duplicate"].as_bool()?,
                    implicit: data["implicit"].as_bool()?,
                },
            );
            Some(json!({"admission":match result{
                discord::Admission::Ignore=>"ignore",
                discord::Admission::Denied=>"denied",
                discord::Admission::Exchange=>"exchange",
            }}))
        }
        "request" => request(data, expected),
        "sessions" => {
            use discord::SessionEdit;
            let source = data["saved"].as_array()?;
            if source.len() > discord::MAX_SESSIONS {
                return None;
            }
            let saved = source.iter().map(session).collect::<Option<Vec<_>>>()?;
            let edit = match data["edit"].as_str()? {
                "open" => SessionEdit::Open,
                "forget" => SessionEdit::Forget(expected?),
                "authorize" => SessionEdit::Authorize(session(&data["next"])?),
                "reauthorize" => SessionEdit::Reauthorize {
                    expected: expected?,
                    connections: data["reviewedConnections"].as_bool()?,
                    next: session(&data["next"])?,
                },
                "renew" => SessionEdit::Renew {
                    expected: expected?,
                    next: session(&data["next"])?,
                },
                _ => return None,
            };
            let plan = discord::session_plan(&saved, edit)?;
            Some(json!({"plan":plan}))
        }
        "authorization" => {
            let owner = expected?;
            let application = data["application"].as_str()?;
            let info = &data["response"];
            let app = &info["application"];
            let user = &info["user"];
            discord::snowflake(owner)?;
            discord::snowflake(application)?;
            if application.len() < 15
                || app["id"].as_str()? != application
                || user["id"].as_str()? != owner
                || automated(user)
            {
                return None;
            }
            let connections = data["connections"].as_bool()?;
            let scopes = info["scopes"].as_array()?;
            if scopes.len() > 4 {
                return None;
            }
            discord::consent(
                connections,
                scopes
                    .iter()
                    .map(Value::as_str)
                    .collect::<Option<Vec<_>>>()?,
            )?;
            let expires = discord::label(info["expires"].as_str()?)?;
            let name = discord::label(app["name"].as_str()?)?;
            Some(
                json!({"application":application,"name":name,"expires":expires,"connections":connections}),
            )
        }
        "grant" => {
            let grant = discord::grant(
                data["connections"].as_bool()?,
                data["type"].as_str()?,
                data["scope"].as_str()?,
                data["seconds"].as_u64()?,
            )?;
            Some(json!({
                "connections":grant.connections,
                "renewAfter":grant.renew_after_seconds,
            }))
        }
        "failure" => {
            let failure = discord::failure(
                u16::try_from(data["status"].as_u64()?).ok()?,
                data["exchange"].as_bool()?,
                data["header"].as_f64(),
                data["body"].as_f64(),
            );
            Some(match failure {
                Failure::Expired => json!({"error":"expired"}),
                Failure::Denied => json!({"error":"denied"}),
                Failure::Limited(delay) => json!({"error":"rateLimited","seconds":delay}),
                Failure::Unavailable => json!({"error":"unavailable"}),
            })
        }
        "serverQuery" => server_query(data, expected?),
        kind @ ("memberCache" | "memberChecks") => {
            let saved = data["saved"].as_array()?;
            if saved.len() > discord::MAX_MEMBER_VIEWS {
                return None;
            }
            let rows = saved
                .iter()
                .map(|row| Some((row[0].as_str()?, row[1].as_u64()?)))
                .collect::<Option<Vec<_>>>()?;
            if kind == "memberChecks" {
                let checks = discord::checked_members(
                    expected?,
                    data["owner"].as_str()?,
                    data["now"].as_u64()?,
                    &rows,
                )?;
                return Some(json!({"order":checks.order,"expiresMs":checks.expires_ms}));
            }
            let order = discord::member_views(
                expected?,
                data["owner"].as_str()?,
                data["guild"].as_str()?,
                data["now"].as_u64()?,
                &rows,
                data["insert"].as_bool()?,
            )?;
            Some(json!({"order":order}))
        }
        "picture_header" => {
            let input = data["header"].as_array()?;
            let mut header = [0u8; 24];
            if input.len() != header.len() {
                return None;
            }
            for (dest, src) in header.iter_mut().zip(input) {
                *dest = u8::try_from(src.as_u64()?).ok()?;
            }
            let bytes = data["bytes"].as_u64()?;
            let allowed = if data["banner"] == true {
                discord::Rendition::Banner.accepts(bytes, &header)
            } else {
                discord::picture_header(bytes, &header)
            };
            Some(json!({"ok":allowed}))
        }
        "favorites" => {
            fn ids(value: &Value) -> Option<Vec<&str>> {
                let rows = value.as_array()?;
                if rows.len() > discord::MAX_GUILDS {
                    return None;
                }
                rows.iter().map(Value::as_str).collect()
            }
            use discord::FavoriteEdit::*;
            let edit = match data["edit"].as_str()? {
                "open" => Open,
                "refresh" => Refresh,
                "set" => Set {
                    guild: data["guild"].as_str()?,
                    enabled: data["enabled"].as_bool()?,
                },
                _ => return None,
            };
            let plan = discord::favorite_servers(
                expected?,
                data["owner"].as_str()?,
                &ids(&data["guilds"])?,
                &ids(&data["favorites"])?,
                edit,
            )?;
            Some(json!({"order":plan.order,"count":plan.count}))
        }
        "changes" => {
            let changes = discord::server_changes(
                expected?,
                data["owner"].as_str()?,
                servers(&data["saved"])?,
                data["user"].as_str()?,
                servers(&data["current"])?,
            )?;
            Some(json!({
                "added":changes.added,
                "renamed":changes.renamed,
                "absent":changes.absent
            }))
        }
        "offline" => {
            let owner = data["owner"].as_str()?;
            let saved_at = data["savedAt"].as_u64()?;
            let saved =
                discord::saved_servers(expected?, owner, saved_at, servers(&data["servers"])?)?;
            let servers: Vec<_> = saved
                .into_iter()
                .map(|s| json!({"id":s.id,"name":s.name}))
                .collect();
            Some(json!({"owner":owner,"savedAt":saved_at,"servers":servers}))
        }
        "directory" => {
            let profile = &data["user"];
            let guilds = data["guilds"].as_array()?;
            if guilds.len() > discord::MAX_GUILDS {
                return None;
            }
            let result = discord::directory(
                expected,
                profile["id"].as_str()?,
                profile["username"].as_str()?,
                profile["global_name"].as_str(),
                automated(profile),
                guilds.iter().map(guild).collect::<Option<_>>()?,
            )?;
            let primary = &profile["primary_guild"];
            let server_tag = result.server_tag(
                primary["identity_enabled"].as_bool() == Some(true),
                primary["identity_guild_id"].as_str(),
                primary["tag"].as_str(),
            );
            let badges = profile["public_flags"].as_u64().map(discord::public_badges);
            let guilds: Vec<_> = result
                .guilds
                .into_iter()
                .map(|g| {
                    let role = match g.role() {
                        Role::Owner => "owner",
                        Role::Administrator => "administrator",
                        Role::Manager => "manager",
                        Role::Member => "member",
                    };
                    json!({
                        "id":g.id, "name":g.name, "role":role, "members":g.members,
                        "online":g.online, "verified":g.verified, "community":g.community,
                        "created":discord::created_at_ms(g.id),
                        "bits":g.permissions.to_string(),
                        "iconPath":discord::picture_path(discord::Picture::GuildIcon,g.id,g.icon),
                        "bannerPath":discord::picture_path(discord::Picture::Banner,g.id,g.banner),
                        "privileges":g.privileges().collect::<Vec<_>>(),
                    })
                })
                .collect();
            Some(json!({
                "id":result.id, "username":result.username, "display":result.display,
                "guilds":guilds, "created":discord::created_at_ms(result.id),
                "badges":badges,
                "avatarPath":discord::picture_path(discord::Picture::Avatar,result.id,profile["avatar"].as_str()),
                "bannerPath":discord::picture_path(discord::Picture::Banner,result.id,profile["banner"].as_str()),
                "accent":profile["accent_color"].as_u64().filter(|v|*v<=0xff_ffff),
                "locale":profile["locale"].as_str().and_then(discord::locale),
                "tag":server_tag.map(|(id, tag)| json!({"id":id,"text":tag})),
            }))
        }
        "connections" => {
            let links = data["connections"].as_array()?;
            if links.len() > discord::MAX_CONNECTIONS {
                return None;
            }
            let rows = links
                .iter()
                .map(|link| {
                    Some(discord::Connection {
                        provider: link["type"].as_str()?,
                        id: link["id"].as_str()?,
                        name: link["name"].as_str()?,
                        verified: link["verified"].as_bool()?,
                        revoked: match link.get("revoked") {
                            None => false,
                            Some(value) => value.as_bool()?,
                        },
                        visibility: link["visibility"].as_u64()?,
                        friend_sync: link["friend_sync"].as_bool(),
                        activity: link["show_activity"].as_bool(),
                    })
                })
                .collect::<Option<Vec<_>>>()?;
            let result = discord::connections(expected?, &rows)?;
            let accounts: Vec<_> = result
                .into_iter()
                .map(|a| {
                    json!({
                        "provider":a.provider, "name":a.name, "verified":a.verified,
                        "revoked":a.revoked,"public":a.public,
                        "friends":a.friend_sync, "activity":a.activity
                    })
                })
                .collect();
            Some(json!({"accounts":accounts}))
        }
        "membership" => {
            let member = &data["member"];
            let user = match member.get("user") {
                None => None,
                Some(user) => Some(user["id"].as_str()?),
            };
            let roles = member["roles"].as_array()?;
            if roles.len() > 250 {
                return None;
            }
            let roles = roles
                .iter()
                .map(Value::as_str)
                .collect::<Option<Vec<_>>>()?;
            let guild = data["guild"].as_str()?;
            let result =
                discord::membership(expected?, user, guild, member["nick"].as_str(), &roles)?;
            Some(
                json!({"guild":guild,"nickname":result.nickname,"roleCount":result.role_count,
                "joined":member["joined_at"].as_str(),"boosting":member["premium_since"].as_str(),
                "timeoutUntil":member["communication_disabled_until"].as_str().and_then(discord::label),
                "avatarPath":discord::picture_path(
                    discord::Picture::MemberAvatar { guild }, expected?, member["avatar"].as_str(),
                ),
                "bannerPath":discord::picture_path(
                    discord::Picture::MemberBanner { guild }, expected?, member["banner"].as_str(),
                ),
                "status":discord::membership_status(
                    member["flags"].as_u64().unwrap_or_default(),
                    member["mute"].as_bool().unwrap_or_default(),
                    member["deaf"].as_bool().unwrap_or_default(),
                ),
                "pending":member["pending"].as_bool().unwrap_or(false)}),
            )
        }
        _ => None,
    }
}

/// Returns bytes written, or -1 on invalid data. No shared native state.
///
/// # Safety
/// Caller provides a readable input of `len` bytes and disjoint writable
/// output of `capacity` bytes, both valid for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_discord_directory_v1(
    input: *const u8,
    len: usize,
    output: *mut u8,
    capacity: usize,
) -> i32 {
    // SAFETY: caller provides disjoint buffers as documented above.
    unsafe { write_reply(input, len, output, capacity, project) }
}

/// Read one page from a selected local data package. Worker isolate only.
///
/// # Safety
/// Caller provides a readable input of `len` bytes and disjoint writable
/// output of `capacity` bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_discord_export_v1(
    input: *const u8,
    len: usize,
    output: *mut u8,
    capacity: usize,
) -> i32 {
    if len > 32 * 1024 {
        return -1;
    }
    // SAFETY: caller provides disjoint buffers as documented above.
    unsafe { write_reply(input, len, output, capacity, export::project) }
}

unsafe fn write_reply(
    input: *const u8,
    len: usize,
    output: *mut u8,
    capacity: usize,
    project: fn(&Value) -> Option<Value>,
) -> i32 {
    if input.is_null()
        || output.is_null()
        || !(1..=MAX_INPUT).contains(&len)
        || !(1..=MAX_OUTPUT).contains(&capacity)
    {
        return -1;
    }
    // SAFETY: caller lends this many initialized bytes for the call.
    let bytes = unsafe { std::slice::from_raw_parts(input, len) };
    let Some(answer) = serde_json::from_slice(bytes)
        .ok()
        .as_ref()
        .and_then(project)
        .and_then(|v| serde_json::to_vec(&v).ok())
    else {
        return -1;
    };
    if answer.len() > capacity {
        return -1;
    }
    // SAFETY: caller guarantees disjoint output with the checked capacity.
    unsafe { std::ptr::copy_nonoverlapping(answer.as_ptr(), output, answer.len()) };
    answer.len() as i32
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn offline_views_never_carry_permissions_or_counts() {
        let data = json!({"kind":"offline","expected":"1","owner":"1","savedAt":123,
        "servers":[{"id":"4","name":"Server","owner":true,"permissions":"8","online":10}]});
        assert_eq!(
            project(&data),
            Some(json!({"owner":"1","savedAt":123,"servers":[{"id":"4","name":"Server"}]}))
        );
    }

    #[test]
    fn server_changes_return_only_indexes_for_the_expected_person() {
        let mut data = json!({"kind":"changes","expected":"1","owner":"1","user":"1",
            "saved":[{"id":"4","name":"Server"},{"id":"9","name":"Gone"}],
            "current":[{"id":"5","name":"Server"},{"id":"4","name":"Renamed"}]});
        assert_eq!(
            project(&data),
            Some(json!({"added":[0],"renamed":[[0,1]],"absent":[1]}))
        );
        data["user"] = json!("2");
        assert!(project(&data).is_none());
        data["owner"] = json!("2");
        assert!(project(&data).is_none());
    }

    #[test]
    fn favorites_are_indices_in_the_users_current_list() {
        let mut data = json!({"kind":"favorites","edit":"set","expected":"1","owner":"1",
            "guilds":["10","20","30"], "favorites":["20"],"guild":"30","enabled":true});
        assert_eq!(project(&data), Some(json!({"order":[2,1,0],"count":2})));
        data["enabled"] = json!(1);
        assert!(project(&data).is_none());
        data["enabled"] = json!(false);
        data["owner"] = json!("2");
        assert!(project(&data).is_none());
    }

    #[test]
    fn checked_member_page_is_read_only() {
        let mut data = json!({"kind":"memberChecks","expected":"1","owner":"1","saved":[["3",1],["4",2]],"now":120001});
        assert_eq!(project(&data), Some(json!({"order":[1],"expiresMs":1})));
        data["now"] = json!(120002);
        assert_eq!(project(&data), Some(json!({"order":[],"expiresMs":null})));
        data["owner"] = json!("2");
        assert!(project(&data).is_none());
    }

    #[test]
    fn membership_views_never_cross_accounts() {
        let mut data = json!({"kind":"memberCache","expected":"1","owner":"1","guild":"4","saved":[["3",1],["4",2]],"now":5,"insert":false});
        assert_eq!(project(&data), Some(json!({"order":[1,0]})));
        data["insert"] = json!(true);
        assert_eq!(project(&data), Some(json!({"order":[null,0]})));
        data["expected"] = json!("2");
        assert!(project(&data).is_none());
    }

    #[test]
    fn directory_search_refuses_invalid_filters_and_preserves_known_counts() {
        let mut data = json!({"kind":"serverQuery","expected":"1","owner":"1",
            "servers":[["2","Elm",false,"16",3,2,true,false],["3","Maple",true,"0",55,29,false,true]],
            "favorites":[],"group":"any","order":"online","managed":false,"favoritesOnly":false});
        assert_eq!(project(&data), Some(json!({"order":[1,0]})));
        data["group"] = json!("community");
        assert_eq!(project(&data), Some(json!({"order":[0]})));
        data["privilege"] = json!("unknown");
        assert!(project(&data).is_none());
        data["privilege"] = json!("manageChannels");
        data["owner"] = json!("3");
        assert!(project(&data).is_none());
    }

    #[test]
    fn replacing_consent_requires_an_explicit_scope_choice() {
        let user =
            json!({"id":"1","username":"u","application":"100000000000000001","connections":false});
        let mut data = json!({"kind":"sessions","edit":"reauthorize","saved":[user],"expected":"1","next":user});
        data["next"]["connections"] = json!(true);
        assert!(project(&data).is_none());
        data["reviewedConnections"] = json!(false);
        assert!(project(&data).is_none());
        data["reviewedConnections"] = json!(true);
        assert_eq!(project(&data), Some(json!({"plan":[null]})));
    }

    #[test]
    fn profile_and_icons_follow_the_sorted_id_without_saving_urls() {
        let hash = "0123456789abcdef0123456789abcdef";
        let data = json!({"kind":"directory","user":{"id":"1","username":"u","avatar":hash},
        "guilds":[
            {"id":"3","name":"Oak","owner":false,"permissions":"0","icon":hash},
            {"id":"2","name":"Elm","owner":false,"permissions":"0","icon":"../other"},
        ]});
        let result = project(&data).unwrap();
        assert_eq!(result["avatarPath"], format!("/avatars/1/{hash}.png"));
        assert_eq!(
            result["guilds"][1]["iconPath"],
            format!("/icons/3/{hash}.png")
        );
        assert_eq!(result["guilds"][0]["iconPath"], Value::Null);
        let mut header = json!({"kind":"picture_header","bytes":1024,"header":vec![0;24]});
        assert_eq!(project(&header), Some(json!({"ok":false})));
        header["header"][0] = json!(256);
        assert!(project(&header).is_none());
    }

    #[test]
    fn only_metadata_for_the_requested_server_invite_is_returned() {
        let link =
            project(&json!({"kind":"inviteLink","raw":"https://discord.gg/ReadMe"})).unwrap();
        let data = json!({"kind":"serverInvite","code":link["code"],"invite":{
          "type":0,"code":"ReadMe","guild":{"id":"3","name":"Reading Club"},"channel":{"id":"5","name":"welcome"},
          "expires_at":null,"flags":1,"approximate_member_count":15,"inviter":{"username":"hidden"},"roles":[{"name":"hidden"}]
        }});
        assert_eq!(
            project(&data),
            Some(json!({
              "guildId":"3","guildName":"Reading Club","channel":"welcome","expires":null,
              "guest":true,"members":15,"online":null
            }))
        );
        for (key, value) in [
            ("type", json!(1)),
            ("type", json!(2)),
            ("code", json!("readme")),
            ("target_type", json!(1)),
            ("target_application", json!({})),
            ("guild", json!({"id":"0","name":"x"})),
            ("channel", json!({"id":"5"})),
            ("expires_at", json!(0)),
        ] {
            let mut bad = data.clone();
            bad["invite"][key] = value;
            assert!(project(&bad).is_none());
        }
    }

    #[test]
    fn announce_supported_v1_operations() {
        let data = project(&json!({"kind":"capabilities"})).unwrap();
        assert_eq!(data["version"], 1);
        let features = data["features"].as_array().unwrap();
        for kind in [
            "directory",
            "grant",
            "connections",
            "sessions",
            "request",
            "badges",
            "appearance",
            "sharing",
            "offline",
            "favorites",
            "serverQuery",
            "memberCache",
            "changes",
            "pictures",
            "reauthorize",
            "authorization",
            "browser",
            "privileges",
            "nativeHttp",
            "localExport",
            "oauthRecovery",
            "completeSignIn",
            "membershipStatus",
            "memberAvatar",
            "memberChecks",
            "serverInvite",
            "nativePictures",
            "channelPosting",
            "channelReactions",
        ] {
            assert!(features.iter().any(|entry| entry == kind));
        }
    }

    #[test]
    fn channel_browser_uses_a_separate_minimal_code_grant() {
        let mut data = json!({
            "kind":"channelBrowser", "application":"100000000000000001",
            "state":"s".repeat(43), "challenge":"c".repeat(43), "connections":false
        });
        let params = project(&data).unwrap();
        assert_eq!(params["scope"], "identify webhook.incoming");
        assert_eq!(params["code_challenge_method"], "S256");
        assert_eq!(params["response_type"], "code");
        assert_eq!(params["prompt"], "consent");
        data["connections"] = json!(true);
        assert!(project(&data).is_none());
        data["kind"] = json!("browser");
        assert_eq!(
            project(&data).unwrap()["scope"],
            "identify guilds guilds.members.read connections"
        );
    }

    #[test]
    fn oauth_issue_output_is_bounded_even_for_unrecognized_codes() {
        let issue =
            |code| project(&json!({"kind":"oauthIssue","code":code,"exchange":false})).unwrap();
        assert_eq!(issue("invalid_scope"), json!({"issue":"scope"}));
        assert_eq!(issue("server_error"), json!({"issue":"unavailable"}));
        assert_eq!(issue("personal text"), json!({"issue":null}));
    }

    #[test]
    fn authorization_binds_app_person_and_granted_scopes() {
        let mut data = json!({"kind":"authorization","expected":"1","application":"100000000000000001","connections":false,
          "response":{"user":{"id":"1","username":"u"},"application":{"id":"100000000000000001","name":"Viewer","description":"Private"},
          "scopes":["guilds.members.read","identify","guilds"],"expires":"2027-01-03T00:00:00Z"}});
        assert_eq!(
            project(&data),
            Some(
                json!({"application":"100000000000000001","name":"Viewer","connections":false,"expires":"2027-01-03T00:00:00Z"})
            )
        );
        data["response"]["user"]["id"] = json!("2");
        assert!(project(&data).is_none());
        data["response"]["user"]["id"] = json!("1");
        data["response"]["scopes"][1] = json!("identify connections");
        assert!(project(&data).is_none());
        data["response"]["scopes"][1] = json!("identify");
        data["application"] = json!("100000000000000002");
        assert!(project(&data).is_none());
    }

    #[test]
    fn only_listed_server_routes_can_trigger_renewal() {
        let mut data = json!({"kind":"request","read":"member","owner":"1","expected":"1",
           "guild":"4","guilds":["3"],"renewIn":0,"retryIn":0,"renewable":true,"connections":false});
        assert_eq!(project(&data), Some(json!({"error":"invalid"})));
        data["guild"] = json!("3");
        assert_eq!(
            project(&data),
            Some(
                json!({"exchange":"refresh_token","identify":"/api/v10/users/@me","path":"/api/v10/users/@me/guilds/3/member","query":null})
            )
        );
        data["read"] = json!("messages");
        assert!(project(&data).is_none());
    }

    #[test]
    fn session_edits_return_only_indexes() {
        let row =
            json!({"id":"1","username":"u","application":"100000000000000001","connections":false});
        let mut data =
            json!({"kind":"sessions","saved":[row],"expected":"1","edit":"renew","next":row});
        assert_eq!(project(&data), Some(json!({"plan":[null]})));
        data["next"]["connections"] = Value::Bool(true);
        assert!(project(&data).is_none());
        data["edit"] = json!("forget");
        assert_eq!(project(&data), Some(json!({"plan":[]})));
    }

    #[test]
    fn reject_scope_mismatch_and_bound_retry_advice() {
        let mut grant = json!({"kind":"grant","type":"Bearer","connections":false,
            "scope":"identify guilds guilds.members.read","seconds":60});
        assert_eq!(project(&grant).unwrap()["renewAfter"], 30);
        grant["connections"] = json!(true);
        assert!(project(&grant).is_none());
        let request = json!({"kind":"failure","status":429,"exchange":false,"body":1.1});
        assert_eq!(
            project(&request),
            Some(json!({"error":"rateLimited","seconds":2}))
        );
    }

    #[test]
    fn linked_projection_omits_external_ids_and_integration_payloads() {
        let data = json!({"kind":"connections","expected":"1","connections":[{
            "id":"external-account", "name":"me", "type":"github","visibility":0,
            "verified":true,"friend_sync":true,"integrations":[{"id":"private"}]
        }]});
        assert_eq!(
            project(&data).unwrap(),
            json!({"accounts":[{
                "provider":"github","name":"me","verified":true,"revoked":false,"public":false,
                "friends":true,"activity":null
            }]})
        );
    }

    #[test]
    fn ignore_private_flags_and_hide_inactive_server_tags() {
        let mut data = json!({"kind":"directory","user":{"id":"1","username":"u",
            "flags":1,"public_flags":64,"locale":"en-GB","accent_color":65280,
            "primary_guild":{"identity_enabled":true,"tag":"TAG","identity_guild_id":"4"}},
            "guilds":[{"id":"4","name":"Server","owner":false,"permissions":"8"}]});
        let out = project(&data).unwrap();
        assert_eq!(out["badges"], json!(["bravery"]));
        assert_eq!(out["locale"], "en-GB");
        assert_eq!(out["accent"], 65280);
        data["user"]["locale"] = json!("invalid/locale");
        data["user"]["accent_color"] = json!(0x1000000);
        let invalid = project(&data).unwrap();
        assert!(invalid["locale"].is_null() && invalid["accent"].is_null());
        assert_eq!(out["tag"], json!({"id":"4","text":"TAG"}));
        data["user"]["primary_guild"]["identity_enabled"] = Value::Null;
        assert!(project(&data).unwrap()["tag"].is_null());
    }

    #[test]
    fn server_avatar_never_falls_back_to_another_user_or_personal_photo() {
        let hash = "a_0123456789abcdef0123456789abcdef";
        let mut data = json!({"kind":"membership","expected":"1","guild":"4","member":{
          "user":{"id":"1","avatar":hash},"roles":[]}});
        assert!(project(&data).unwrap()["avatarPath"].is_null());
        data["member"]["avatar"] = json!(hash);
        assert_eq!(
            project(&data).unwrap()["avatarPath"],
            format!("/guilds/4/users/1/avatars/{hash}.png")
        );
        data["member"]["user"]["id"] = json!("2");
        assert!(project(&data).is_none());
    }

    #[test]
    fn personal_member_status_ignores_unknown_and_non_boolean_fields() {
        let mut data = json!({"kind":"membership","expected":"1","guild":"4","member":{
          "user":{"id":"1","flags":128},"roles":[],"flags":1040,"mute":true,"deaf":"true"}});
        assert_eq!(
            project(&data).unwrap()["status"],
            json!(["voiceGuest", "tagBlocked", "muted"])
        );
        data["member"]["flags"] = json!(-1);
        assert_eq!(project(&data).unwrap()["status"], json!(["muted"]));
        data["member"]["user"]["id"] = json!("2");
        assert!(project(&data).is_none());
    }

    #[test]
    fn project_guild_flags_and_only_the_active_users_timeout() {
        let data = json!({"kind":"directory","user":{"id":"1","username":"u"},
            "guilds":[{"id":"4","name":"Server","owner":false,"permissions":"1099511627778"}]});
        let out = project(&data).unwrap();
        assert_eq!(
            out["guilds"][0]["privileges"],
            json!(["timeoutMembers", "kickMembers"])
        );
        let mut member = json!({"kind":"membership","expected":"1","guild":"4","member":{
          "user":{"id":"1"},"roles":[],"communication_disabled_until":"2030-01-01T10:00:00Z"}});
        assert_eq!(
            project(&member).unwrap()["timeoutUntil"],
            "2030-01-01T10:00:00Z"
        );
        member["member"]["user"]["id"] = json!("2");
        assert!(project(&member).is_none());
    }

    #[test]
    fn current_user_only_and_bounded_output() {
        let mut data = json!({"kind":"directory","user":{"id":"1","username":"u"},
            "guilds":[{"id":"4","name":"Server","owner":false,"permissions":"8","features":["VERIFIED"]}]});
        let bytes = serde_json::to_vec(&data).unwrap();
        let mut buf = [0; 1024];
        let mut run = |n| {
            // SAFETY: the two disjoint buffers outlive this call.
            unsafe { conest_discord_directory_v1(bytes.as_ptr(), bytes.len(), buf.as_mut_ptr(), n) }
        };
        assert_eq!(run(1), -1);
        let len = run(1024);
        assert!(len > 0);
        let out: Value = serde_json::from_slice(&buf[..len as usize]).unwrap();
        assert_eq!(out["guilds"][0]["role"], "administrator");
        assert_eq!(out["guilds"][0]["verified"], true);
        data["user"]["bot"] = json!(true);
        assert!(project(&data).is_none());
        let mut me = json!({"kind":"membership","expected":"1","guild":"3","member":{"user":{"id":"2"},"roles":[]}});
        assert!(project(&me).is_none());
        me["member"]["user"]["id"] = json!("1");
        assert_eq!(project(&me).unwrap()["roleCount"], 0);
    }
}
