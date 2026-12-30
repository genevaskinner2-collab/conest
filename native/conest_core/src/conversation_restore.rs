//! Recover the local display of historical transfer controls without
//! deleting or rewriting their original payloads. A matching JSON string
//! alone never establishes the kind of a message in an old vault.

use crate::history_index::{EXCLUDED, LegacyControl, ReadClock, adjust_clock};

pub const BATCH: usize = 512;
pub const WIDTH: usize = 4;
pub const SLOT: usize = 2;
pub const MAX_ID: usize = 27;
pub const MAX_BODY: usize = 128;
const MAX_NUMBER: i64 = 999_999_999;

fn key(value: &str, prefix: &str) -> bool {
    value.strip_prefix(prefix).is_some_and(|hex| {
        hex.len() == 20
            && hex
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

fn number(value: &str) -> Option<i64> {
    if value.is_empty()
        || value.len() > 9
        || (value.len() != 1 && value.starts_with('0'))
        || !value.bytes().all(|c| c.is_ascii_digit())
    {
        return None;
    }
    value.parse().ok()
}

/// Exact nightly.8 spelling. Return one for pause/resume, or a nonzero
/// total in the high word with received blocks in the low word. Bounds
/// are checked again against the actual transfer before hiding the row.
pub fn parse_control(id: &str, body: &str) -> Option<i64> {
    let (attachment, fields) = body
        .strip_prefix(r#"{"attachmentId":""#)?
        .strip_suffix('}')?
        .split_once(r#"","#)?;
    if !key(attachment, "att-") {
        return None;
    }
    if key(id, "apause-") {
        return matches!(fields, r#""paused":true"# | r#""paused":false"#).then_some(1);
    }
    if !key(id, "aprog-") {
        return None;
    }
    let (received, total) = fields
        .strip_prefix(r#""received":"#)?
        .split_once(r#","total":"#)?;
    let received = number(received)?;
    let total = number(total)?;
    (total > 0).then_some((total << 32) | received)
}

/// Each restoration owns a table indexed by anonymous candidate attachment
/// slots. Record every matching file, even one whose ownership is invalid.
/// A second occurrence makes the slot ambiguous for all following pages.
pub fn index_files(state: &mut [i64], rows: &[i64]) -> Option<()> {
    if !shape(state, rows) {
        return None;
    }
    for row in rows.chunks_exact(WIDTH) {
        let [slot, legacy, outbound, blocks]: [i64; WIDTH] = row.try_into().ok()?;
        if !matches!(legacy, 0 | 1) || !matches!(outbound, 0 | 1) || blocks < 0 {
            return None;
        }
        let entry = state
            .chunks_exact_mut(SLOT)
            .nth(usize::try_from(slot).ok()?)?;
        if entry[0] == 0 {
            entry[0] = 1 | (legacy << 1) | (outbound << 2);
            entry[1] = blocks;
        } else {
            entry.copy_from_slice(&[-1, 0]);
        }
    }
    Some(())
}

fn shape(state: &[i64], rows: &[i64]) -> bool {
    state.len().is_multiple_of(SLOT)
        && !rows.is_empty()
        && rows.len().is_multiple_of(WIDTH)
        && rows.len() <= BATCH * WIDTH
}

const LEGACY: i64 = 64;
const OUTBOUND: i64 = 128;

fn suppressed(state: &[i64], slot: i64, flags: i64, payload: i64) -> Option<bool> {
    if slot == -1 {
        return (flags & !(LEGACY | OUTBOUND) == 0 && payload == 0).then_some(false);
    }
    if flags & OUTBOUND != 0 {
        return None;
    }
    let file = state.chunks_exact(SLOT).nth(usize::try_from(slot).ok()?)?;
    let progress = if payload == 1 {
        None
    } else {
        let received = payload & 0xffff_ffff;
        let total = payload >> 32;
        if received > MAX_NUMBER || !(1..=MAX_NUMBER).contains(&total) {
            return None;
        }
        Some((received, total))
    };
    if !matches!(file[0], -1 | 0 | 1 | 3 | 5 | 7) || file[1] < 0 {
        return None;
    }
    let control = LegacyControl {
        direct: flags & 1 != 0,
        paired: flags & 2 != 0,
        own: flags & 4 != 0,
        incoming: flags & 8 != 0,
        seen: flags & 16 != 0,
        plain: flags & 32 != 0,
        legacy_file: matches!(file[0], 3 | 7),
        sending_file: file[0] == 7,
        blocks: file[1],
        progress,
    };
    Some(control.suppress())
}

/// The first word becomes 0 for no change, 1 to restore visibility,
/// 2 or 3 for a read or unread adjusted arrival, and 4 for a verified
/// historical control. Suppression preserves the old recorded timestamp.
pub fn repair(state: &[i64], rows: &mut [i64], read: i64, now: i64) -> Option<()> {
    if !shape(state, rows) {
        return None;
    }
    for row in rows.chunks_exact_mut(WIDTH) {
        let [slot, flags, arrival, payload]: [i64; WIDTH] = row[..].try_into().ok()?;
        if !(0..=255).contains(&flags) {
            return None;
        }
        let adjusted = adjust_clock(ReadClock::RestoreArrival, read, arrival, now)?;
        let was_hidden = flags & LEGACY != 0;
        row[0] = if suppressed(state, slot, flags, payload)? {
            if was_hidden { 0 } else { 4 }
        } else if flags & OUTBOUND == 0 && adjusted != EXCLUDED {
            if adjusted == now { 2 } else { 3 }
        } else {
            i64::from(was_hidden)
        };
    }
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_the_exact_bounded_wire_spellings_only() {
        let id = "aprog-0123456789abcdef0123";
        let pause = "apause-11111111111111111111";
        let body = r#"{"attachmentId":"att-1234567890abcdef0000","received":0,"total":999999999}"#;
        assert_eq!(parse_control(id, body), Some(MAX_NUMBER << 32));
        assert_eq!(parse_control(pause, body), None);
        assert_eq!(parse_control(&id.to_uppercase(), body), None);
        assert_eq!(parse_control(id, &body.replace(":0,", ":00,")), None);
        assert_eq!(parse_control(id, &body.replace(":0,", ":+0,")), None);
        assert_eq!(parse_control(id, &body.replace("999999999", "0")), None);
        assert_eq!(
            parse_control(id, &body.replace("999999999", "1000000000")),
            None
        );
        assert_eq!(parse_control(id, &body.replace("abcdef", "aBcdef")), None);
        assert_eq!(parse_control(id, &format!("{body}\n")), None);
        let stopped = r#"{"attachmentId":"att-1234567890abcdef0000","paused":false}"#;
        assert_eq!(parse_control(pause, stopped), Some(1));
        assert_eq!(
            parse_control(pause, &stopped.replace("false", "true")),
            Some(1)
        );
        assert_eq!(parse_control(id, stopped), None);
    }

    #[test]
    fn a_late_duplicate_invalidates_even_a_valid_prior_file() {
        let mut state = [0; 6];
        index_files(&mut state, &[0, 1, 1, 2, 1, 1, 0, 2, 2, 1, 1, 2]).unwrap();
        let progress = (2 << 32) | 1;
        let mut rows = [
            0,
            59,
            20,
            progress,
            1,
            59,
            20,
            progress,
            1,
            59,
            20,
            1,
            2,
            59,
            20,
            progress,
            2,
            59 | LEGACY,
            20,
            progress,
        ];
        let before = rows;
        repair(&state, &mut rows, 19, 10).unwrap();
        assert_eq!(
            [rows[0], rows[4], rows[8], rows[12], rows[16]],
            [4, 3, 4, 4, 0]
        );
        index_files(&mut state, &[2, 0, 0, 0]).unwrap();
        index_files(&mut state, &[2, 1, 1, 2]).unwrap();
        rows = before;
        repair(&state, &mut rows, 20, 10).unwrap();
        assert_eq!(
            [rows[0], rows[4], rows[8], rows[12], rows[16]],
            [4, 2, 4, 2, 2]
        );
    }

    #[test]
    fn retains_the_exact_unread_boundary_and_rejects_bad_facts() {
        let mut rows = [
            -1,
            0,
            20,
            0,
            -1,
            0,
            21,
            0,
            -1,
            OUTBOUND | LEGACY,
            21,
            0,
            -1,
            LEGACY,
            10,
            0,
            -1,
            OUTBOUND,
            22,
            0,
        ];
        repair(&[], &mut rows, 20, 10).unwrap();
        assert_eq!(
            [rows[0], rows[4], rows[8], rows[12], rows[16]],
            [2, 3, 1, 1, 0]
        );
        assert_eq!(repair(&[], &mut [-1, 0, 1, 0], EXCLUDED, EXCLUDED), None);
        assert_eq!(repair(&[], &mut [0, 59, 1, 1], EXCLUDED, 0), None);
        assert_eq!(repair(&[7, 2], &mut [0, 59, 1, 0], EXCLUDED, 0), None);
        assert_eq!(repair(&[7, 2], &mut [0, 256, 1, 1], EXCLUDED, 0), None);
        assert_eq!(
            repair(&[7, 2], &mut [0, 59 | OUTBOUND, 1, 1], EXCLUDED, 0),
            None
        );
        assert_eq!(index_files(&mut [0, 0], &[i64::MAX, 1, 0, 2]), None);
        assert_eq!(index_files(&mut [0], &[0, 1, 0, 2]), None);
        assert_eq!(index_files(&mut [0, 0], &[0, 1, 2, 2]), None);
    }
}
