//! Optional append encoder for one immutable, already published message
//! prefix. The old input must be the full authenticated, validated primary,
//! never the compacted backup projection. No plaintext survives this call.
use super::{Field, INVALID};
use serde::de::{DeserializeSeed, Error, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::value::RawValue;
use sha2::{Digest, Sha256};
use std::sync::{LazyLock, Mutex};
use std::{fmt, ops::Range};

const LIMIT: usize = 2 * 1024 * 1024;
const CHATS: usize = 64;
const ROWS: usize = 4096;
const MAX_APPENDED: usize = 100;
const DIGEST: usize = 32;
const TICKET: usize = 8;

// Each v2 append can carry one Rust-parsed range across commit workers.
// Never look up a range by digest alone or accept offsets from the caller.
// A ticket is consumed once and belongs to the store's published witness.
// An eviction, restart, retry or busy lock just takes the v1 parse path.
#[derive(Default)]
struct Memo {
    serial: u64,
    slots: [Option<Stored>; 8],
}

struct Stored {
    ticket: u64,
    digest: [u8; DIGEST],
    chat: usize,
    count: usize,
    span: Range<usize>,
}

impl Memo {
    fn take(
        &mut self,
        ticket: u64,
        digest: &[u8; DIGEST],
        chat: usize,
        prefix: usize,
    ) -> Option<Range<usize>> {
        let index = ticket as usize % self.slots.len();
        let slot = &mut self.slots[index];
        let stored = slot.as_ref()?;
        if stored.ticket != ticket
            || &stored.digest != digest
            || stored.chat != chat
            || stored.count != prefix
        {
            return None;
        }
        Some(slot.take()?.span)
    }

    fn remember(
        &mut self,
        digest: [u8; DIGEST],
        chat: usize,
        count: usize,
        span: Range<usize>,
    ) -> Option<u64> {
        let ticket = self.serial.checked_add(1)?;
        self.serial = ticket;
        let index = ticket as usize % self.slots.len();
        self.slots[index] = Some(Stored {
            ticket,
            digest,
            chat,
            count,
            span,
        });
        Some(ticket)
    }
}

static MEMO: LazyLock<Mutex<Memo>> = LazyLock::new(Default::default);

fn width(memo: Option<&Mutex<Memo>>) -> usize {
    if memo.is_some() {
        DIGEST + TICKET
    } else {
        DIGEST
    }
}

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
    memo: Option<&Mutex<Memo>>,
) -> Option<usize> {
    let (witness, clear) = data.split_at_mut(width(memo));
    let (digest, handle) = witness.split_at_mut(DIGEST);
    let (len, next) = if old_len == 0 {
        // Establish a witness on a full encoding. The caller adopts it
        // only after publication. Defer parsing until a real append.
        (clear.len(), None)
    } else {
        let (old, sparse) = clear.split_at(old_len);
        let actual: [u8; DIGEST] = Sha256::digest(old).into();
        if actual[..] != *digest {
            return None;
        }
        let held = memo
            .and_then(|table| {
                let ticket = u64::from_le_bytes(handle[..].try_into().ok()?);
                if ticket == 0 {
                    return None;
                }
                table.try_lock().ok()?.take(ticket, &actual, chat, prefix)
            })
            .or_else(|| rows(old, chat, prefix))?;
        let fresh = rows(sparse, chat, count - prefix)?;
        let at = fresh.start;
        // The sparse header usually fits in the non-row bytes of the
        // old snapshot. Put the rows directly in their final position,
        // keeping the incoming header intact until it can be copied.
        let end = at + held.len();
        let len = sparse.len() + held.len() + 1;
        let next = at..fresh.end + held.len() + 1;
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
        (len, Some(next))
    };
    let hash: [u8; DIGEST] = Sha256::digest(&clear[..len]).into();
    digest.copy_from_slice(&hash);
    if let Some(table) = memo {
        let ticket = next.and_then(|span| table.try_lock().ok()?.remember(hash, chat, count, span));
        handle.copy_from_slice(&ticket.unwrap_or_default().to_le_bytes());
    }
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
    // SAFETY: v1 supplies a 32-byte witness before the two inputs.
    unsafe { dispatch(data, old_len, new_len, chat, prefix, count, None) }
}

/// As v1, with an additional 8-byte opaque ticket after the digest. A null
/// pointer with zero lengths requests ABI 2. Only Rust retains row offsets,
/// for at most eight recent appends. No pointer or clear bytes are retained.
///
/// # Safety
/// The caller supplies exclusive access to 40 + old_len + new_len initialized
/// bytes and wipes this entire allocation before releasing it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_vault_append_rows_v2(
    data: *mut u8,
    old_len: usize,
    new_len: usize,
    chat: usize,
    prefix: usize,
    count: usize,
) -> i64 {
    // SAFETY: v2 supplies a 40-byte witness before the two inputs.
    unsafe { dispatch(data, old_len, new_len, chat, prefix, count, Some(&MEMO)) }
}

unsafe fn dispatch(
    data: *mut u8,
    old_len: usize,
    new_len: usize,
    chat: usize,
    prefix: usize,
    count: usize,
    memo: Option<&Mutex<Memo>>,
) -> i64 {
    if data.is_null() {
        return if old_len == 0 && new_len == 0 {
            if memo.is_some() { 2 } else { 1 }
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
    let size = width(memo) + old_len + new_len;
    if data.addr().checked_add(size).is_none() {
        return INVALID;
    }
    // SAFETY: the combined size is bounded above and the caller owns data.
    let bytes = unsafe { std::slice::from_raw_parts_mut(data, size) };
    encode(bytes, old_len, chat, prefix, count, memo).map_or(INVALID, |len| len as i64)
}

#[cfg(test)]
mod tests {
    use super::*;

    type Append = unsafe extern "C" fn(*mut u8, usize, usize, usize, usize, usize) -> i64;

    #[test]
    fn probes_preserve_v1_and_require_the_extended_v2_witness() {
        let null = std::ptr::null_mut();
        unsafe {
            assert_eq!(conest_vault_append_rows_v1(null, 0, 0, 0, 0, 0), 1);
            assert_eq!(conest_vault_append_rows_v2(null, 0, 0, 0, 0, 0), 2);
            assert_eq!(conest_vault_append_rows_v2(null, 1, 0, 0, 0, 0), INVALID);
        }
    }

    fn call(old: &[u8], fresh: &[u8], chat: usize, prefix: usize, count: usize) -> Option<Vec<u8>> {
        let run =
            |width, invoke: Append| run_append(width, invoke, old, fresh, chat, prefix, count);
        let result = run(DIGEST, conest_vault_append_rows_v1);
        assert_eq!(run(DIGEST + TICKET, conest_vault_append_rows_v2), result);
        result
    }

    fn run_append(
        width: usize,
        invoke: Append,
        old: &[u8],
        fresh: &[u8],
        chat: usize,
        prefix: usize,
        count: usize,
    ) -> Option<Vec<u8>> {
        let mut bytes = vec![0; width];
        bytes.extend_from_slice(old);
        if !old.is_empty() {
            let prime = unsafe { invoke(bytes.as_mut_ptr(), 0, old.len(), chat, 0, prefix) };
            if prime != old.len() as i64 {
                return None;
            }
            assert_eq!(bytes[width..], *old);
            assert!(bytes[DIGEST..width].iter().all(|b| *b == 0));
        }
        bytes.extend_from_slice(fresh);
        let original = bytes.clone();
        let result = unsafe {
            invoke(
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
        let clear = &bytes[width..width + result as usize];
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
        chain(None);
        chain(Some(&Mutex::new(Memo::default())));
    }

    fn chain(memo: Option<&Mutex<Memo>>) {
        let width = width(memo);
        let mut old = br#"{"conversations":[{"messages":[{"n":0}]}]}"#.to_vec();
        let mut digest = Sha256::digest(&old).to_vec();
        digest.resize(width, 0);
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
                dispatch(
                    work.as_mut_ptr(),
                    old.len(),
                    sparse.len(),
                    0,
                    i,
                    i + 1,
                    memo,
                )
            };
            let expected = doc(&(0..=i).map(row).collect::<Vec<_>>().join(","));
            assert_eq!(result, expected.len() as i64);
            assert_eq!(work[width..width + expected.len()], expected);
            digest = work[..width].to_vec();
            if let Some(table) = memo {
                let ticket = u64::from_le_bytes(digest[DIGEST..].try_into().unwrap());
                let entries = table.lock().unwrap();
                let mut live = entries.slots.iter().flatten();
                let stored = live.next().unwrap();
                assert_eq!(stored.ticket, ticket);
                assert_eq!(stored.span, rows(&expected, 0, i + 1).unwrap());
                assert!(live.next().is_none(), "prior ticket was not consumed");
            }
            old = expected;
        }
    }

    #[test]
    fn ticket_requires_exact_turn_and_owner_and_is_bounded() {
        let mut memo = Memo::default();
        let digest = [1; DIGEST];
        let ticket = memo.remember(digest, 2, 200, 400..500).unwrap();
        assert!(memo.take(ticket, &[2; DIGEST], 2, 200).is_none());
        assert!(memo.take(ticket, &digest, 1, 200).is_none());
        assert!(memo.take(ticket, &digest, 2, 201).is_none());
        assert_eq!(memo.take(ticket, &digest, 2, 200), Some(400..500));
        assert!(memo.take(ticket, &digest, 2, 200).is_none());
        let evicted = memo.remember(digest, 2, 200, 400..500).unwrap();
        for _ in 0..memo.slots.len() {
            memo.remember(digest, 2, 200, 400..500).unwrap();
        }
        assert!(memo.take(evicted, &digest, 2, 200).is_none());
        memo.serial = u64::MAX;
        assert!(memo.remember(digest, 2, 200, 400..500).is_none());
    }

    #[test]
    fn v2_uses_the_old_reader_on_a_busy_or_missing_ticket_and_rejects_stale_bytes() {
        let memo = Mutex::new(Memo::default());
        let width = width(Some(&memo));
        let old = br#"{"conversations":[{"messages":[{},{}]}]}"#.as_slice();
        let fresh = br#"{"conversations":[{"messages":[{"id":"new"}]}]}"#.as_slice();
        let expected = call(old, fresh, 0, 2, 3).unwrap();
        let digest = Sha256::digest(old).into();
        let ticket = memo
            .lock()
            .unwrap()
            .remember(digest, 0, 2, rows(old, 0, 2).unwrap())
            .unwrap();

        let work = |handle: u64| {
            let mut work = digest.to_vec();
            work.extend_from_slice(&handle.to_le_bytes());
            work.extend_from_slice(old);
            work.extend_from_slice(fresh);
            work
        };
        let run = |bytes: &mut [u8]| encode(bytes, old.len(), 0, 2, 3, Some(&memo));
        let mut stale = work(ticket);
        stale[width + rows(old, 0, 2).unwrap().start] = b'!';
        let original = stale.clone();
        assert!(run(&mut stale).is_none());
        assert_eq!(stale, original);
        // Even a caller-supplied digest matching different bytes does not
        // convey authority to splice without parsing the old rows.
        let changed = Sha256::digest(&stale[width..width + old.len()]);
        stale[..DIGEST].copy_from_slice(&changed);
        let original = stale.clone();
        assert!(run(&mut stale).is_none());
        assert_eq!(stale, original);

        let mut absent = work(ticket + 1);
        assert_eq!(run(&mut absent), Some(expected.len()));
        assert_eq!(absent[width..width + expected.len()], expected);
        let _held = memo.lock().unwrap();
        let mut busy = work(ticket);
        assert_eq!(run(&mut busy), Some(expected.len()));
        assert_eq!(busy[width..width + expected.len()], expected);
        assert_eq!(busy[DIGEST..width], [0; TICKET]);
    }

    #[test]
    fn rejects_changed_witness_ambiguous_fields_shapes_counts_and_limits() {
        let one = br#"{"conversations":[{"messages":[{}]}]}"#.as_slice();
        let mut stale = vec![0; DIGEST];
        stale.extend_from_slice(one);
        stale.extend_from_slice(one);
        let original = stale.clone();
        assert!(encode(&mut stale, one.len(), 0, 1, 2, None).is_none());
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
