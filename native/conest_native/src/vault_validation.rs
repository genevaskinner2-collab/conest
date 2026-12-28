//! Borrow row boundaries from an already authenticated V1 snapshot. Never
//! use this projection to recover a vault or to write the backup itself.
use conest_core::vault_validation::{Kind, MAX_BLOCKS, Proof, Validation};
use serde::Deserialize;
use serde::de::{DeserializeSeed, Error, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::value::RawValue;
use sha2::{Digest, Sha256};
use std::fmt;
use std::ops::Range;

mod append;

const MAX_BYTES: usize = 64 * 1024 * 1024;
const MAX_CONVERSATIONS: usize = 8192;
const INVALID: i64 = -1;

#[derive(Deserialize)]
#[serde(field_identifier, rename_all = "lowercase")]
enum Field {
    Contacts,
    Conversations,
    Messages,
    #[serde(other)]
    Other,
}

#[derive(Clone, Copy)]
enum Part {
    Snapshot,
    Conversation,
    Conversations,
    Rows(Kind),
}

// Drive the deserializer once. Only row boundaries are borrowed. In
// particular, avoid deserializing a conversation's entire messages array
// once for the snapshot, again for its conversation, and again for rows.
struct Scan<'a> {
    plan: &'a mut Validation,
    bytes: &'a [u8],
    part: Part,
}

impl Scan<'_> {
    fn child(&mut self, part: Part) -> Scan<'_> {
        Scan {
            plan: self.plan,
            bytes: self.bytes,
            part,
        }
    }
}

impl<'de> DeserializeSeed<'de> for Scan<'_> {
    type Value = ();

    fn deserialize<D: serde::Deserializer<'de>>(self, de: D) -> Result<(), D::Error> {
        match self.part {
            Part::Snapshot | Part::Conversation => de.deserialize_map(self),
            Part::Conversations | Part::Rows(_) => de.deserialize_seq(self),
        }
    }
}

impl<'de> Visitor<'de> for Scan<'_> {
    type Value = ();

    fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str("bounded V1 vault rows")
    }

    fn visit_map<A: MapAccess<'de>>(mut self, mut map: A) -> Result<(), A::Error> {
        let mut contacts = false;
        let mut chats = false;
        let mut messages = false;
        while let Some(field) = map.next_key::<Field>()? {
            let (seen, part) = match (self.part, field) {
                (Part::Snapshot, Field::Contacts) => (&mut contacts, Part::Rows(Kind::Contact)),
                (Part::Snapshot, Field::Conversations) => (&mut chats, Part::Conversations),
                (Part::Conversation, Field::Messages) => (&mut messages, Part::Rows(Kind::Message)),
                _ => {
                    map.next_value::<IgnoredAny>()?;
                    continue;
                }
            };
            if *seen {
                return Err(A::Error::custom("duplicate vault field"));
            }
            *seen = true;
            map.next_value_seed(self.child(part))?;
        }
        if (contacts && chats) || messages {
            Ok(())
        } else {
            Err(A::Error::custom("incomplete vault"))
        }
    }

    fn visit_seq<A: SeqAccess<'de>>(mut self, mut seq: A) -> Result<(), A::Error> {
        if let Part::Rows(kind) = self.part {
            let bytes = self.bytes;
            let base = bytes.as_ptr().addr();
            // Only Ok(None) ends the stream. A syntax error, non-object or
            // bad range invalidates the plan, even after a complete block.
            let rows =
                std::iter::from_fn(|| seq.next_element::<&RawValue>().transpose()).map(|row| {
                    let row = row.ok()?.get();
                    if !row.starts_with('{') {
                        return None;
                    }
                    let start = row.as_ptr().addr().checked_sub(base)?;
                    let end = start.checked_add(row.len())?;
                    (end <= bytes.len()).then_some(start..end)
                });
            self.plan
                .scan_array(kind, rows, |kind, count, span: Range<usize>| {
                    let tag = match kind {
                        Kind::Contact => 1,
                        Kind::Message => 2,
                    };
                    Sha256::new()
                        .chain_update(b"conest.vault.backup.rows.v1")
                        .chain_update([tag, count as u8])
                        .chain_update(&bytes[span])
                        .finalize()
                        .into()
                })
                .ok_or_else(|| A::Error::custom("invalid or excessive vault rows"))
        } else {
            for _ in 0..MAX_CONVERSATIONS {
                if seq
                    .next_element_seed(self.child(Part::Conversation))?
                    .is_none()
                {
                    return Ok(());
                }
            }
            if seq.next_element::<IgnoredAny>()?.is_some() {
                return Err(A::Error::custom("too many conversations"));
            }
            Ok(())
        }
    }
}

fn project(bytes: &mut [u8], prior: &[u8], capacity: usize) -> Option<(usize, Vec<Proof>)> {
    if bytes.first() != Some(&b'{') {
        return None;
    }
    let mut plan = Validation::new(prior)?;
    let mut de = serde_json::Deserializer::from_slice(bytes);
    Scan {
        plan: &mut plan,
        bytes,
        part: Part::Snapshot,
    }
    .deserialize(&mut de)
    .ok()?;
    de.end().ok()?;
    plan.apply(bytes, capacity)
}

/// Operation 0 returns ABI 1. Operation 1 takes one scratch allocation
/// [authenticated clear bytes][prior 32-byte proofs][next proof capacity].
/// The upper 32 bits of the result hold the projected byte count, the low
/// 32 bits the next proof count. Any unsupported input selects a complete
/// validation in the caller. The caller wipes the allocation on return.
///
/// # Safety
/// For operation 1, data must point to an initialized exclusive buffer
/// of length len + 32 * (known + capacity). No pointer is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_vault_validation_v1(
    op: u32,
    data: *mut u8,
    len: usize,
    known: usize,
    capacity: usize,
) -> i64 {
    if op == 0 {
        return 1;
    }
    if op != 1
        || data.is_null()
        || len == 0
        || len > MAX_BYTES
        || known > MAX_BLOCKS
        || capacity > MAX_BLOCKS
    {
        return INVALID;
    }
    let size = len + (known + capacity) * 32;
    if data.addr().checked_add(size).is_none() {
        return INVALID;
    }
    // SAFETY: bounded by the limits above and the caller's allocation.
    let all = unsafe { std::slice::from_raw_parts_mut(data, size) };
    let (bytes, state) = all.split_at_mut(len);
    let (prior, next) = state.split_at_mut(known * 32);
    let Some((n, proofs)) = project(bytes, prior, capacity) else {
        return INVALID;
    };
    next[..proofs.len() * 32].copy_from_slice(proofs.as_flattened());
    ((n as i64) << 32) | proofs.len() as i64
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn sample() -> Value {
        let messages: Vec<_> = (0..35)
            .map(|i| json!({"id":i,"body":"🕯️\\\" },]"}))
            .collect();
        json!({"contacts":[{"name":"old"}], "noise":{"messages":messages},
            "conversations":[{"messages":messages,"id":"room"},{"messages":[]}],
            "pending":[1,2],"keep":"世界"})
    }

    fn call(raw: &[u8], prior: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
        let mut buf = raw.to_vec();
        let (n, next) = project(&mut buf, prior, MAX_BLOCKS)?;
        buf.truncate(n);
        Some((buf, next.into_flattened()))
    }

    #[test]
    fn only_unchanged_typed_blocks_are_reused() {
        let mut value = sample();
        let bytes = serde_json::to_vec(&value).unwrap();
        let (all, prior) = call(&bytes, &[]).unwrap();
        assert_eq!(all, bytes);
        assert_eq!(prior.len(), 5 * 32);
        let (few, next) = call(&all, &prior).unwrap();
        assert_eq!(prior, next);
        let compact: Value = serde_json::from_slice(&few).unwrap();
        assert_eq!(compact["contacts"], json!([]));
        assert_eq!(compact["conversations"][0]["messages"], json!([]));
        assert_eq!(compact["noise"], value["noise"]);
        assert_eq!(compact["keep"], value["keep"]);
        value["conversations"][0]["messages"][17]["id"] = json!(null);
        value["conversations"][1]["messages"] = value["contacts"].clone();
        value["pending"] = json!("bad");
        let (few, changed) = call(&serde_json::to_vec(&value).unwrap(), &prior).unwrap();
        assert_ne!(changed, prior);
        let compact: Value = serde_json::from_slice(&few).unwrap();
        let messages = compact["conversations"][0]["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 10);
        assert_eq!(messages[7]["id"], Value::Null);
        assert_eq!(compact["conversations"][1]["messages"], value["contacts"]);
        assert_eq!(compact["pending"], json!("bad"));
    }

    #[test]
    fn duplicate_names_unsupported_shapes_and_incomplete_rows_use_full_validation() {
        for raw in [
            r#"{"contacts":[],"contacts":[],"conversations":[]}"#,
            r#"{"contacts":[],"\u0063ontacts":[],"conversations":[]}"#,
            r#"{"contacts":[],"conversations":[{"messages":[],"messages":[]}]}"#,
            r#"{"contacts":[true],"conversations":[]}"#,
            r#"{"contacts":[],"conversations":[[[]]]}"#,
            r#"{"contacts":[],"conversations":[{"messages":[{},"#,
            r#"[[],[]]"#,
        ] {
            assert!(call(raw.as_bytes(), &[]).is_none(), "{raw}");
        }
    }

    #[test]
    fn invalid_row_after_a_proven_block_cannot_be_treated_as_end_of_array() {
        let rows = [r#"{"id":1}"#; conest_core::vault_validation::BLOCK].join(",");
        let prefix = format!(r#"{{"contacts":[],"conversations":[{{"messages":[{rows}"#);
        let valid = format!("{prefix}]}}]}}");
        let (_, prior) = call(valid.as_bytes(), &[]).unwrap();
        assert_eq!(prior.len(), 32);
        for tail in [",null]}]}", ",[]]}]}", ",]}]}", ",{", ",{\"bad\":]}]}"] {
            let mut work = format!("{prefix}{tail}").into_bytes();
            let original = work.clone();
            assert!(project(&mut work, &prior, MAX_BLOCKS).is_none(), "{tail}");
            assert_eq!(work, original);
        }
    }

    #[test]
    fn projections_follow_fields_even_when_their_order_changes() {
        let first = br#"{"contacts":[{"id":"a"}],"conversations":[{"messages":[{"id":"b"}]}]}"#;
        let (_, prior) = call(first, &[]).unwrap();
        let other = br#"{"conversations":[{"messages":[{"id":"b"}],"contacts":[{"id":"a"}]}],"messages":[{"id":"b"}],"\u0063ontacts":[{"id":"a"}]}"#;
        let (compact, next) = call(other, &prior).unwrap();
        let expected = br#"{"conversations":[{"messages":[],"contacts":[{"id":"a"}]}],"messages":[{"id":"b"}],"\u0063ontacts":[]}"#;
        assert_eq!(compact, expected);
        let (restored, _) = call(first, &next).unwrap();
        assert_eq!(
            restored,
            br#"{"contacts":[],"conversations":[{"messages":[]}]}"#
        );
    }

    #[test]
    fn invalid_tail_or_excess_chats_leave_the_input_untouched() {
        let (_, prior) = call(br#"{"contacts":[{}],"conversations":[]}"#, &[]).unwrap();
        for n in [MAX_CONVERSATIONS, MAX_CONVERSATIONS + 1] {
            let chats = vec![r#"{"messages":[]}"#; n].join(",");
            let json = format!(r#"{{"contacts":[{{}}],"conversations":[{chats}]}}"#);
            assert_eq!(
                call(json.as_bytes(), &prior).is_some(),
                n == MAX_CONVERSATIONS
            );
        }
        for content in [
            r#"{"contacts":[{}],"conversations":[]}{}"#,
            r#"{"contacts":[{}],"conversations":[{"messages":[],"\u006dessages":[]}]}"#,
            r#"{"contacts":[{}],"conversations":[{}]}"#,
            r#"{"contacts":[{}],"conversations":[{"messages":[5]}]}"#,
            r#"{"contacts":[{}],"conversations":[{"messages":{}}]}"#,
        ] {
            let mut work = content.as_bytes().to_vec();
            assert!(project(&mut work, &prior, MAX_BLOCKS).is_none());
            assert_eq!(work, content.as_bytes());
        }
    }

    #[test]
    fn buffer_contract_and_real_abi_round_trip() {
        let json = serde_json::to_vec(&sample()).unwrap();
        let n = json.len();
        let mut buffer = vec![0; n + 10 * 32];
        buffer[..n].copy_from_slice(&json);
        let ptr = buffer.as_mut_ptr();
        // SAFETY: all successful calls fit the allocation. Invalid scalar
        // lengths are rejected before the pointer is used.
        unsafe {
            assert_eq!(
                conest_vault_validation_v1(0, std::ptr::null_mut(), 0, 0, 0),
                1
            );
            assert_eq!(conest_vault_validation_v1(1, ptr, n, 0, 4), INVALID);
            assert_eq!(buffer[..n], json);
            assert_eq!(
                conest_vault_validation_v1(1, ptr, n, 0, 5),
                ((n as i64) << 32) | 5
            );
            let result = conest_vault_validation_v1(1, ptr, n, 5, 5);
            assert_eq!(result & 0xffff_ffff, 5);
            assert!(result >> 32 > 0 && result >> 32 < n as i64);
            assert_eq!(&buffer[n..n + 160], &buffer[n + 160..]);
            assert_eq!(
                conest_vault_validation_v1(1, ptr, MAX_BYTES + 1, 0, 0),
                INVALID
            );
            assert_eq!(
                conest_vault_validation_v1(1, ptr, n, MAX_BLOCKS + 1, 0),
                INVALID
            );
        }
    }
}
