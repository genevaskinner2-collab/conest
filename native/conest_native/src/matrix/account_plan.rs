//! Admission and rotation of standalone Matrix accounts. Only public
//! session metadata crosses the planner, never access or refresh grants.
use std::collections::HashSet;

use matrix_sdk::{reqwest::Url, ruma::UserId};
use serde_json::{Value, json};

const LIMIT: usize = 16;
const MAX_INPUT: usize = 128 * 1024;

#[derive(Debug, PartialEq, Eq)]
struct Account<'a> {
    user: &'a str,
    device: &'a str,
    store: &'a str,
    server: &'a str,
    application: Option<&'a str>,
}

fn label(value: &Value) -> Option<&str> {
    let name = value.as_str()?;
    (!name.is_empty() && name.len() <= 255 && !name.chars().any(char::is_control)).then_some(name)
}

fn account(row: &Value) -> Option<Account<'_>> {
    let user = label(&row["userId"])?;
    UserId::parse(user).ok()?;
    let device = label(&row["deviceId"])?;
    let server = row["homeserver"].as_str()?;
    if server.len() > 2048 {
        return None;
    }
    let url = Url::parse(server).ok()?;
    let safe = match url.scheme() {
        "https" => true,
        "http" => matches!(url.host_str()?, "127.0.0.1" | "[::1]" | "localhost"),
        _ => false,
    };
    if !safe
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    let application = match row.get("oauthClientId") {
        None | Some(Value::Null) => None,
        Some(value) => Some(label(value)?),
    };
    let store = row["store"].as_str()?;
    let id = store.strip_prefix('s')?;
    if id.len() != 32
        || !id
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    {
        return None;
    }
    Some(Account {
        user,
        device,
        server,
        store,
        application,
    })
}

fn plan(data: &Value) -> Option<Value> {
    let rows = data["saved"].as_array()?;
    if rows.len() > LIMIT {
        return None;
    }
    let mut identities = HashSet::with_capacity(rows.len() + 1);
    let mut stores = HashSet::with_capacity(rows.len());
    if let Some(main) = data.get("primary") {
        identities.insert((label(&main["userId"])?, label(&main["deviceId"])?));
    }
    let mut selected = None;
    let expected = data.get("expected").map(Value::as_str);
    let mut positions = Vec::with_capacity(rows.len() + 1);
    for (index, row) in rows.iter().enumerate() {
        let saved = account(row)?;
        if !identities.insert((saved.user, saved.device)) || !stores.insert(saved.store) {
            return None;
        }
        if expected == Some(Some(saved.store)) {
            selected = Some((index, saved));
        }
        positions.push(Some(index));
    }
    match data["edit"].as_str()? {
        "open" if expected.is_none() && data.get("next").is_none() => {}
        "add" if expected.is_none() && rows.len() < LIMIT => {
            let new = account(&data["next"])?;
            if identities.contains(&(new.user, new.device)) || stores.contains(new.store) {
                return None;
            }
            positions.push(None);
        }
        "renew" => {
            let (index, prior) = selected?;
            if prior != account(&data["next"])? {
                return None;
            }
            positions[index] = None;
        }
        "remove" if data.get("next").is_none() => {
            positions.remove(selected?.0);
        }
        _ => return None,
    }
    Some(json!(positions))
}

/// # Safety
/// Caller lends readable input and disjoint writable output for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_matrix_accounts_v1(
    input: *const u8,
    len: usize,
    output: *mut u8,
    capacity: usize,
) -> i32 {
    if input.is_null()
        || output.is_null()
        || !(1..=MAX_INPUT).contains(&len)
        || !(1..=1024).contains(&capacity)
    {
        return -1;
    }
    // SAFETY: the caller keeps the bounded byte slice initialized during this call.
    let bytes = unsafe { std::slice::from_raw_parts(input, len) };
    let Some(wire) = serde_json::from_slice(bytes)
        .ok()
        .as_ref()
        .and_then(plan)
        .and_then(|v| serde_json::to_vec(&v).ok())
    else {
        return -1;
    };
    if wire.len() > capacity {
        return -1;
    }
    // SAFETY: the caller supplies disjoint storage with the verified capacity.
    unsafe {
        std::ptr::copy_nonoverlapping(wire.as_ptr(), output, wire.len());
    }
    wire.len() as i32
}

#[cfg(test)]
mod tests {
    use super::*;
    fn row(id: usize) -> Value {
        json!({"userId":format!("@user{id}:example.org"),"deviceId":"PHONE","store":format!("s{id:032x}"),
            "homeserver":"https://example.org/"})
    }
    #[test]
    fn only_a_selected_account_can_change_and_never_its_identity() {
        let mut data = json!({"saved":[row(1),row(2)],"edit":"open"});
        assert_eq!(plan(&data), Some(json!([0, 1])));
        data["edit"] = json!("add");
        data["next"] = row(3);
        assert_eq!(plan(&data), Some(json!([0, 1, null])));
        data["edit"] = json!("renew");
        data["expected"] = row(2)["store"].clone();
        assert!(plan(&data).is_none());
        data["next"] = row(2);
        assert_eq!(plan(&data), Some(json!([0, null])));
        for field in ["deviceId", "homeserver", "userId", "oauthClientId", "store"] {
            let mut changed = data.clone();
            changed["next"][field] = json!("changed");
            assert!(plan(&changed).is_none());
        }
        data["edit"] = json!("remove");
        data.as_object_mut().unwrap().remove("next");
        assert_eq!(plan(&data), Some(json!([0])));
        data["expected"] = row(3)["store"].clone();
        assert!(plan(&data).is_none());
    }
    #[test]
    fn ambiguous_owners_and_insecure_destinations_do_not_restore() {
        let mut data = json!({"saved":[row(1)],"edit":"add","next":row(2)});
        data["primary"] = row(2);
        assert!(plan(&data).is_none());
        data["primary"] = row(3);
        assert!(plan(&data).is_some());
        data["next"]["store"] = row(1)["store"].clone();
        assert!(plan(&data).is_none());
        data["next"] = row(2);
        data["next"]["userId"] = row(1)["userId"].clone();
        assert!(plan(&data).is_none());
        for server in [
            "http://example.org",
            "https://me:pass@example.org",
            "https://example.org/?route",
            "other",
        ] {
            data["next"] = row(2);
            data["next"]["homeserver"] = json!(server);
            assert!(plan(&data).is_none());
        }
        data["next"] = row(2);
        data["next"]["store"] = json!("legacy");
        assert!(plan(&data).is_none());
    }
}
