//! Optional append encoder for one immutable, already published message
//! prefix. The old input must be the full authenticated, validated primary,
//! never the compacted backup projection. Nothing survives this call.
use super::{Field, INVALID};
use serde::de::{DeserializeSeed, Error, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::value::RawValue;
use sha2::{Digest, Sha256};
use std::{fmt, ops::Range};

const LIMIT: usize = 2 * 1024 * 1024;
const CHATS: usize = 64;
const ROWS: usize = 4096;
const MAX_APPENDED: usize = 100;
const DIGEST: usize = 32;

#[derive(Clone, Copy)]
enum Target {
    Snapshot,
    Chats,
    Chat,
    Rows,
}

#[derive(Clone, Copy)]
struct Find {
    target: Target,
    chat: usize,
    count: usize,
    base: usize,
}

impl<'de> DeserializeSeed<'de> for Find {
    type Value = Range<usize>;

    fn deserialize<D: serde::Deserializer<'de>>(self, de: D) -> Result<Self::Value, D::Error> {
        match self.target {
            Target::Snapshot | Target::Chat => de.deserialize_map(self),
            Target::Chats | Target::Rows => de.deserialize_seq(self),
        }
    }
}

impl<'de> Visitor<'de> for Find {
    type Value = Range<usize>;

    fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str("one bounded conversation prefix")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut found = None;
        while let Some(key) = map.next_key::<Field>()? {
            let target = match (self.target, key) {
                (Target::Snapshot, Field::Conversations) => Target::Chats,
                (Target::Chat, Field::Messages) => Target::Rows,
                _ => {
                    map.next_value::<IgnoredAny>()?;
                    continue;
                }
            };
            if found.is_some() {
                return Err(A::Error::custom("ambiguous array"));
            }
            found = Some(map.next_value_seed(Find { target, ..self })?);
        }
        found.ok_or_else(|| A::Error::custom("missing array"))
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        if let Target::Chats = self.target {
            let mut found = None;
            for index in 0..CHATS {
                if index == self.chat {
                    found = seq.next_element_seed(Find {
                        target: Target::Chat,
                        ..self
                    })?;
                    if found.is_none() {
                        return Err(A::Error::custom("missing conversation"));
                    }
                } else if seq.next_element::<IgnoredAny>()?.is_none() {
                    break;
                }
            }
            // deserialize_seq requires the closing delimiter after the visit.
            return found.ok_or_else(|| A::Error::custom("missing conversation"));
        }
        let mut span = 0..0;
        for i in 0..self.count {
            let raw = seq
                .next_element::<&RawValue>()?
                .ok_or_else(|| A::Error::custom("missing row"))?;
            let row = raw.get();
            let start = row
                .as_ptr()
                .addr()
                .checked_sub(self.base)
                .ok_or_else(|| A::Error::custom("unborrowed row"))?;
            if !row.starts_with('{') || (i != 0 && start != span.end + 1) {
                return Err(A::Error::custom("unexpected row"));
            }
            if i == 0 {
                span.start = start;
            }
            span.end = start + row.len();
        }
        Ok(span)
    }
}

fn rows(bytes: &[u8], chat: usize, count: usize) -> Option<Range<usize>> {
    let mut de = serde_json::Deserializer::from_slice(bytes);
    let span = Find {
        target: Target::Snapshot,
        chat,
        count,
        base: bytes.as_ptr().addr(),
    }
    .deserialize(&mut de)
    .ok()?;
    de.end().ok()?;
    if span.start == 0
        || bytes.get(span.start - 1) != Some(&b'[')
        || bytes.get(span.end) != Some(&b']')
    {
        return None;
    }
    Some(span)
}

fn encode(
    data: &mut [u8],
    old_len: usize,
    chat: usize,
    prefix: usize,
    count: usize,
) -> Option<usize> {
    let (digest, clear) = data.split_at_mut(DIGEST);
    let len = if old_len == 0 {
        // Establish a witness on a full encoding. The caller adopts it
        // only after publication, discarding it on any failed write.
        clear.len()
    } else {
        let (old, sparse) = clear.split_at(old_len);
        if Sha256::digest(old)[..] != *digest {
            return None;
        }
        let held = rows(old, chat, prefix)?;
        let at = rows(sparse, chat, count - prefix)?.start;
        // The sparse header usually fits in the non-row bytes of the
        // old snapshot. Put the rows directly in their final position,
        // keeping the incoming header intact until it can be copied.
        let end = at + held.len();
        let len = sparse.len() + held.len() + 1;
        if end <= old_len {
            if held.start != at {
                clear.copy_within(held, at);
            }
            clear.copy_within(old_len..old_len + at, 0);
            clear[end] = b',';
            clear.copy_within(old_len + at.., end + 1);
        } else {
            // A growing header would be overwritten by the rows. Move
            // the old rows and comma first, then rotate the header in.
            let insert = held.len() + 1;
            clear.copy_within(held, 0);
            clear[insert - 1] = b',';
            clear.copy_within(old_len.., insert);
            clear[..insert + at].rotate_right(at);
        }
        len
    };
    digest.copy_from_slice(&Sha256::digest(&clear[..len]));
    Some(len)
}

/// A null pointer with zero lengths requests ABI 1. Otherwise one caller-
/// owned allocation holds [32-byte witness][old clear][new full or sparse
/// clear]. Return the full clear length at byte 32 and replace the witness.
/// No pointer is retained. A negative result selects ordinary serialization.
///
/// # Safety
/// The caller supplies exclusive access to 32 + old_len + new_len initialized
/// bytes and wipes this entire allocation before releasing it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_vault_append_rows_v1(
    data: *mut u8,
    old_len: usize,
    new_len: usize,
    chat: usize,
    prefix: usize,
    count: usize,
) -> i64 {
    if data.is_null() {
        return if old_len == 0 && new_len == 0 {
            1
        } else {
            INVALID
        };
    }
    if new_len == 0
        || new_len > LIMIT
        || old_len > LIMIT - new_len
        || chat >= CHATS
        || count > ROWS
        || prefix >= count
        || (prefix != 0 && count - prefix > MAX_APPENDED)
        || (old_len == 0) != (prefix == 0)
    {
        return INVALID;
    }
    let size = DIGEST + old_len + new_len;
    if data.addr().checked_add(size).is_none() {
        return INVALID;
    }
    // SAFETY: the combined size is bounded above and the caller owns data.
    let bytes = unsafe { std::slice::from_raw_parts_mut(data, size) };
    encode(bytes, old_len, chat, prefix, count).map_or(INVALID, |len| len as i64)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(old: &[u8], fresh: &[u8], chat: usize, prefix: usize, count: usize) -> Option<Vec<u8>> {
        let mut bytes = vec![0; DIGEST];
        bytes.extend_from_slice(old);
        if !old.is_empty() {
            let prime = unsafe {
                conest_vault_append_rows_v1(bytes.as_mut_ptr(), 0, old.len(), chat, 0, prefix)
            };
            if prime != old.len() as i64 {
                return None;
            }
            assert_eq!(bytes[DIGEST..], *old);
        }
        bytes.extend_from_slice(fresh);
        let original = bytes.clone();
        let result = unsafe {
            conest_vault_append_rows_v1(
                bytes.as_mut_ptr(),
                old.len(),
                fresh.len(),
                chat,
                prefix,
                count,
            )
        };
        if result == INVALID {
            assert_eq!(bytes, original);
            return None;
        }
        let clear = &bytes[DIGEST..DIGEST + result as usize];
        assert_eq!(bytes[..DIGEST], Sha256::digest(clear)[..]);
        Some(clear.to_vec())
    }

    #[test]
    fn preserves_unicode_escapes_other_chats_and_new_metadata_exactly() {
        let first = r#"{"id":"one","body":"🌍 \\ \" },] \n \u0000 \ud800","messages":[{}]}"#;
        let second = r#"{"id":"two","body":"ع\u2028"}"#;
        let last = r#"{"id":"three","reactions":{"d":["☕"]}}"#;
        let snapshot = |tag: &str, body: &str| {
            format!(
                r#"{{"conversations":[{{"messages":[{{"id":"{tag}"}}]}},{{"messages":[{body}],"id":"self"}},{{"messages":[]}}],"messages":[{{}}],"tag":"{tag}"}}"#
            )
        };
        let held = snapshot("old", &format!("{first},{second}"));
        let sparse = snapshot("now", last);
        let expected = snapshot("now", &format!("{first},{second},{last}"));
        assert_eq!(
            call(held.as_bytes(), sparse.as_bytes(), 1, 2, 3).unwrap(),
            expected.as_bytes()
        );
    }

    #[test]
    fn caps_the_appended_page_independently_of_the_full_row_limit() {
        let snapshot = |n: usize| {
            format!(
                r#"{{"conversations":[{{"messages":[{}]}}]}}"#,
                vec!["{}"; n].join(",")
            )
            .into_bytes()
        };
        let prefix = ROWS - MAX_APPENDED;
        let old = snapshot(prefix);
        assert_eq!(
            call(&old, &snapshot(MAX_APPENDED), 0, prefix, ROWS).unwrap(),
            snapshot(ROWS)
        );
        assert!(call(&old, &snapshot(MAX_APPENDED + 1), 0, prefix, ROWS + 1).is_none());
        assert!(call(&snapshot(200), &snapshot(101), 0, 200, 301).is_none());
    }

    #[test]
    fn header_growth_up_to_and_across_the_old_buffer_boundary() {
        let doc = |padding: usize, messages: &str| {
            let tag = "x".repeat(padding);
            format!(r#"{{"tag":"{tag}","conversations":[{{"messages":[{messages}]}}]}}"#)
        };
        let prior = r#"{"id":1},{"id":2}"#;
        let fresh = r#"{"id":3}"#;
        let combined = format!("{prior},{fresh}");
        let old = doc(32, prior);
        let room = old.len() - rows(old.as_bytes(), 0, 2).unwrap().end;
        for padding in [0, 31, 32, 33, 32 + room - 1, 32 + room, 33 + room, 8192] {
            let sparse = doc(padding, fresh);
            let actual = call(old.as_bytes(), sparse.as_bytes(), 0, 2, 3).unwrap();
            assert_eq!(actual, doc(padding, &combined).as_bytes(), "{padding}");
        }
    }

    #[test]
    fn appended_data_and_next_witness_are_reusable_without_repriming() {
        let mut old = br#"{"conversations":[{"messages":[{"n":0}]}]}"#.to_vec();
        let mut digest = Sha256::digest(&old).to_vec();
        for i in 1..=12 {
            let pad = "x".repeat(if i % 2 == 0 { 3500 } else { i });
            let doc = |body: &str| {
                format!(r#"{{"draft":"{pad}","conversations":[{{"messages":[{body}]}}]}}"#)
                    .into_bytes()
            };
            let row = |index| format!(r#"{{"n":{index}}}"#);
            let sparse = doc(&row(i));
            let mut work = digest;
            work.extend_from_slice(&old);
            work.extend_from_slice(&sparse);
            let result = unsafe {
                conest_vault_append_rows_v1(work.as_mut_ptr(), old.len(), sparse.len(), 0, i, i + 1)
            };
            let expected = doc(&(0..=i).map(row).collect::<Vec<_>>().join(","));
            assert_eq!(result, expected.len() as i64);
            assert_eq!(work[DIGEST..DIGEST + expected.len()], expected);
            digest = work[..DIGEST].to_vec();
            old = expected;
        }
    }

    #[test]
    fn rejects_changed_witness_ambiguous_fields_shapes_counts_and_limits() {
        let one = br#"{"conversations":[{"messages":[{}]}]}"#.as_slice();
        let mut stale = vec![0; DIGEST];
        stale.extend_from_slice(one);
        stale.extend_from_slice(one);
        let original = stale.clone();
        assert!(encode(&mut stale, one.len(), 0, 1, 2).is_none());
        assert_eq!(stale, original);
        for bad in [
            r#"{"conversations":[{"messages":[{}],"messag\u0065s":[{}]}]}"#,
            r#"{"conversations":[{"messages":[{}]}],"conversations":[]}"#,
            r#"{"conversations":[{"messages":[{},{}]}]}"#,
            r#"{"conversations":[{"messages":[true]}]}"#,
            r#"{"conversations":[{"messages":[]}]}"#,
            r#"{"conversations":[{"messages":[{}]}]}x"#,
            r#"{"conversations":[{"messages":[{}"#,
            r#"{"conversations":[[]]}"#,
        ] {
            assert!(call(one, bad.as_bytes(), 0, 1, 2).is_none(), "{bad}");
            assert!(call(bad.as_bytes(), one, 0, 1, 2).is_none(), "{bad}");
        }
        let many = format!(
            r#"{{"conversations":[{}]}}"#,
            vec![r#"{"messages":[{}]}"#; CHATS + 1].join(",")
        );
        assert!(call(one, many.as_bytes(), 0, 1, 2).is_none());
        for (chat, prefix, count) in [
            (0, 2, 3),
            (0, 1, 3),
            (0, 1, 1),
            (1, 1, 2),
            (0, 1, ROWS + 1),
            (CHATS, 1, 2),
        ] {
            assert!(call(one, one, chat, prefix, count).is_none());
        }
        let full = vec![1; LIMIT];
        assert_eq!(call(&[], &full, 0, 0, 1).unwrap(), full);
        assert!(call(one, &full, 0, 1, 2).is_none());
    }
}
