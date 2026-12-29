//! Bind the SDK's encrypted event cache to the current membership.
//! The state store's custom-value API does not encrypt values. Store only
//! fixed-size fingerprints of recently synced event IDs there. Message
//! bodies, sender IDs and attachment metadata stay in the SDK event cache.
use serde_json::Value;
use sha2::{Digest, Sha256};

const MAX_EVENTS: usize = 48;
const MAX_BYTES: usize = 512 * 1024;
const WIDTH: usize = 32;

pub struct Batch {
    ids: Vec<String>,
    gap: bool,
}

fn event_id<'a>(room: &str, event: &'a Value) -> Option<&'a str> {
    let id = event["event_id"].as_str()?;
    (id.starts_with('$') && id.len() <= 255 && !event.get("room_id").is_some_and(|id| id != room))
        .then_some(id)
}

impl Batch {
    pub fn capture(owner: &str, room: &str, events: &[Value], gap: bool) -> Self {
        let mut batch = Self {
            ids: Vec::with_capacity(events.len().min(MAX_EVENTS)),
            gap,
        };
        for event in events.iter().rev().take(MAX_EVENTS) {
            if event["type"] == "m.room.member" && event["state_key"] == owner {
                batch.gap = true;
                break;
            }
            if let Some(id) = event_id(room, event) {
                batch.ids.push(id.to_owned());
            } else {
                batch.gap = true;
                break;
            }
        }
        batch
    }
}

pub struct Window<'a> {
    pub owner: &'a str,
    pub room: &'a str,
    pub membership: &'a str,
}

impl Window<'_> {
    fn stamp(&self, id: &str) -> [u8; WIDTH] {
        let mut digest = Sha256::new();
        digest.update(b"conest/matrix/synced/v1");
        for key in [self.owner, self.room, self.membership, id] {
            digest.update((key.len() as u64).to_le_bytes());
            digest.update(key.as_bytes());
        }
        digest.finalize().into()
    }

    /// Sync supplies the oldest event first. Do not retain a previous
    /// prefix across a gap, a rejoin, or a malformed event.
    #[cfg(test)]
    fn record(&self, previous: &[u8], events: &[Value], gap: bool) -> Vec<u8> {
        self.merge(previous, Batch::capture(self.owner, self.room, events, gap))
    }

    pub fn merge(&self, previous: &[u8], batch: Batch) -> Vec<u8> {
        let mut result = Vec::with_capacity(MAX_EVENTS * WIDTH);
        for id in batch.ids {
            result.extend_from_slice(&self.stamp(&id));
        }
        if !batch.gap && previous.len().is_multiple_of(WIDTH) {
            let count = previous.len().min(MAX_EVENTS * WIDTH - result.len());
            result.extend_from_slice(&previous[..count]);
        }
        result
    }

    /// Only a contiguous suffix may be shown. An asynchronous SDK write
    /// might still be catching up with a redaction or a limited sync.
    pub fn read<'a>(
        &self,
        saved: &[u8],
        newest_first: impl Iterator<Item = &'a str>,
    ) -> Vec<Value> {
        if saved.len() > WIDTH * MAX_EVENTS || !saved.len().is_multiple_of(WIDTH) {
            return Vec::new();
        }
        let mut rows = Vec::new();
        let mut bytes = 0;
        for (stamp, raw) in saved.chunks_exact(WIDTH).zip(newest_first) {
            if raw.len() > MAX_BYTES - bytes {
                break;
            }
            let Ok(event) = serde_json::from_str::<Value>(raw) else {
                break;
            };
            if !event_id(self.room, &event).is_some_and(|id| self.stamp(id) == stamp) {
                break;
            }
            bytes += raw.len();
            rows.push(event);
        }
        rows.reverse();
        rows
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn first() -> Window<'static> {
        Window {
            owner: "@me:x",
            room: "!chat:x",
            membership: "$join",
        }
    }
    fn event(id: &str) -> Value {
        json!({"event_id":id,"type":"m.room.message","content":{"body":"private"}})
    }
    fn read(window: &Window<'_>, saved: &[u8], events: &[Value]) -> Vec<Value> {
        let raw = events
            .iter()
            .rev()
            .map(Value::to_string)
            .collect::<Vec<_>>();
        window.read(saved, raw.iter().map(String::as_str))
    }
    #[test]
    fn a_membership_or_room_change_never_reuses_history() {
        let events = [event("$one"), event("$two")];
        let saved = first().record(&[], &events, false);
        assert_eq!(saved.len(), 2 * WIDTH);
        assert_eq!(read(&first(), &saved, &events), events);
        for foreign in [
            Window {
                owner: "@other:x",
                ..first()
            },
            Window {
                room: "!other:x",
                ..first()
            },
            Window {
                membership: "$rejoin",
                ..first()
            },
        ] {
            assert!(read(&foreign, &saved, &events).is_empty());
        }
        let changed = [
            event("$one"),
            json!({"event_id":"$two","room_id":"!other:x"}),
        ];
        assert!(read(&first(), &saved, &changed).is_empty());
        assert!(read(&first(), &saved[1..], &events).is_empty());
    }
    #[test]
    fn wait_for_the_redaction_and_cut_at_gaps_or_membership_changes() {
        let events = [
            event("$one"),
            event("$two"),
            json!({"event_id":"$cut","type":"m.room.redaction","redacts":"$one"}),
        ];
        let saved = first().record(&[], &events[..2], false);
        let all = first().record(&saved, &events[2..], false);
        assert!(read(&first(), &all, &events[..2]).is_empty());
        assert!(read(&first(), &saved, &events).is_empty());
        assert_eq!(read(&first(), &all, &events), events);
        let gap = first().record(&saved, &events[2..], true);
        assert_eq!(read(&first(), &gap, &events), events[2..]);
        let join = json!({"event_id":"$join","type":"m.room.member","state_key":"@me:x"});
        let latest = first().record(&saved, &[join, event("$two")], false);
        assert_eq!(read(&first(), &latest, &events[..2]), events[1..2]);
    }
    #[test]
    fn encrypted_cache_projection_has_row_and_byte_limits() {
        let mut events = (0..100)
            .map(|id| event(&format!("${id}")))
            .collect::<Vec<_>>();
        let saved = first().record(&[], &events, false);
        assert_eq!(read(&first(), &saved, &events), events[52..]);
        events[98]["content"] = json!("x".repeat(MAX_BYTES));
        assert_eq!(read(&first(), &saved, &events), events[99..]);
    }
}
