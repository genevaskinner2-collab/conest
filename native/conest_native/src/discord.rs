//! Bounded projection of the OAuth user's own profile and server directory.
//! Only HTTP response bodies for the supported read routes cross this ABI.

use conest_core::discord::{self, Guild, Role};
use serde_json::{Value, json};

const MAX_INPUT: usize = 2 * 1024 * 1024;
const MAX_OUTPUT: usize = 256 * 1024;

fn count(value: &Value) -> Option<u32> {
    u32::try_from(value.as_u64()?).ok()
}

fn guild(data: &Value) -> Option<Guild<'_>> {
    let permissions = data["permissions"].as_str()?.parse().ok()?;
    let features = data["features"].as_array();
    let has = |feature: &str| {
        features.is_some_and(|list| list.iter().any(|f| f.as_str() == Some(feature)))
    };
    Some(Guild {
        id: data["id"].as_str()?,
        name: data["name"].as_str()?,
        owner: data["owner"].as_bool()?,
        permissions,
        members: count(&data["approximate_member_count"]),
        online: count(&data["approximate_presence_count"]),
        community: has("COMMUNITY"),
        verified: has("VERIFIED"),
    })
}

fn project(data: &Value) -> Option<Value> {
    let expected = match data.get("expected") {
        None | Some(Value::Null) => None,
        Some(id) => Some(id.as_str()?),
    };
    match data["kind"].as_str()? {
        "directory" => {
            let profile = &data["user"];
            let guilds = data["guilds"].as_array()?;
            if guilds.len() > discord::MAX_GUILDS {
                return None;
            }
            let automated = ["bot", "system"]
                .iter()
                .any(|&key| profile.get(key).is_some_and(|v| v.as_bool() != Some(false)));
            let result = discord::directory(
                expected,
                profile["id"].as_str()?,
                profile["username"].as_str()?,
                profile["global_name"].as_str(),
                automated,
                guilds.iter().map(guild).collect::<Option<_>>()?,
            )?;
            let guilds: Vec<_> = result.guilds.into_iter().map(|g| {
                let role = match g.role() {
                    Role::Owner => "owner",
                    Role::Administrator => "administrator",
                    Role::Manager => "manager",
                    Role::Member => "member",
                };
                json!({"id":g.id,"name":g.name,"role":role,"members":g.members,"online":g.online,"verified":g.verified,"community":g.community})
            }).collect();
            Some(
                json!({"id":result.id,"username":result.username,"display":result.display,"guilds":guilds}),
            )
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
                    })
                })
                .collect::<Option<Vec<_>>>()?;
            let result = discord::connections(expected?, &rows)?;
            let accounts: Vec<_> = result
                .into_iter()
                .map(|a| {
                    json!({
                        "provider":a.provider, "name":a.name, "verified":a.verified,
                        "revoked":a.revoked,"public":a.public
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
    fn linked_projection_omits_external_ids_and_integration_payloads() {
        let data = json!({"kind":"connections","expected":"1","connections":[{
            "id":"external-account", "name":"me", "type":"github","visibility":0,
            "verified":true,"integrations":[{"id":"private"}]
        }]});
        assert_eq!(
            project(&data).unwrap(),
            json!({"accounts":[{
                "provider":"github","name":"me","verified":true,"revoked":false,"public":false
            }]})
        );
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
