//! Local conversation settings and folder membership. No profile keys,
//! labels, drafts or recipient addresses are retained by the core.
use std::collections::BTreeSet;

const MAX_TIME: i64 = 8_640_000_000_000_000_000;
pub const ABSENT: i64 = i64::MIN;
const PERMANENT: u8 = 4;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Settings {
    /// Pinned, archived, permanently muted, mentions only.
    pub flags: u8,
    pub until: i64,
    pub muted: bool,
    pub dismiss: bool,
    pub changed: bool,
}

fn time(value: i64) -> bool {
    (-MAX_TIME..=MAX_TIME).contains(&value)
}

/// The three nibbles describe stored settings, fields mentioned by an
/// update and new values. The timed mute is a deadline on this device.
pub fn settings(bits: u16, now: i64, old_until: i64, duration: i64) -> Option<Settings> {
    let old = (bits & 15) as u8;
    let mask = ((bits >> 4) & 15) as u8;
    let values = (bits >> 8) as u8;
    if values & !mask != 0 || !time(now) || (old_until != ABSENT && !time(old_until)) {
        return None;
    }
    let mut flags = (old & !mask) | values;
    let until = if mask & PERMANENT == 0 {
        old_until
    } else if values & PERMANENT != 0 && duration != ABSENT {
        flags &= !PERMANENT;
        let deadline = now.checked_add(duration)?;
        if !time(deadline) {
            return None;
        }
        deadline
    } else {
        ABSENT
    };
    let muted = flags & PERMANENT != 0 || until > now;
    Some(Settings {
        flags,
        until,
        muted,
        dismiss: values & PERMANENT != 0 && muted,
        changed: old != flags || until != old_until,
    })
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FolderAction {
    Skip,
    Create,
    Update,
    Delete,
    Reorder,
    InvalidName,
    Missing,
}

pub fn folder_action(
    event: u8,
    length: i64,
    index: i64,
    destination: i64,
    name_units: i64,
) -> Option<FolderAction> {
    use FolderAction::*;
    if length < 0 || name_units < -1 || event > 3 {
        return None;
    }
    let exists = (0..length).contains(&index);
    let valid = (1..=48).contains(&name_units);
    Some(match event {
        0 if valid => Create,
        0 => InvalidName,
        1 if !exists => Missing,
        1 if name_units == -1 || valid => Update,
        1 => InvalidName,
        2 if exists => Delete,
        3 if exists && (0..length).contains(&destination) && destination != index => Reorder,
        _ => Skip,
    })
}

pub const MAX_IDS: usize = 2048;
pub const MAX_UNITS: usize = 131_072;

/// Stable first occurrence of each non-empty, already trimmed UTF-16
/// identifier. Comparing code units exactly also preserves legacy data
/// containing unpaired surrogates.
pub fn member_ordinals(units: &[u16], ends: &[u32], output: &mut [u32]) -> Option<usize> {
    if ends.len() > MAX_IDS
        || units.len() > MAX_UNITS
        || output.len() < ends.len()
        || !ends.is_sorted()
        || ends.last().copied().unwrap_or_default() as usize != units.len()
    {
        return None;
    }
    let mut seen = BTreeSet::new();
    let mut start = 0;
    let mut kept = 0;
    for (index, &end) in ends.iter().enumerate() {
        let end = end as usize;
        if end > start && seen.insert(&units[start..end]) {
            output[kept] = index as u32;
            kept += 1;
        }
        start = end;
    }
    Some(kept)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unrelated_updates_never_reset_a_timer_or_extend_an_expired_mute() {
        let timed = settings(0x441, 10, ABSENT, 5).unwrap();
        assert_eq!(
            timed,
            Settings {
                flags: 1,
                until: 15,
                muted: true,
                dismiss: true,
                changed: true
            }
        );
        let pinned = settings(0x221, 15, 15, ABSENT).unwrap();
        assert_eq!(
            pinned,
            Settings {
                flags: 3,
                until: 15,
                muted: false,
                dismiss: false,
                changed: true
            }
        );
        let permanent = settings(0x443, 15, 17, ABSENT).unwrap();
        assert!(permanent.muted && permanent.dismiss && permanent.until == ABSENT);
        let unmute = settings(0x47, 15, 17, 5).unwrap();
        assert!(!unmute.muted && !unmute.dismiss && unmute.until == ABSENT && unmute.flags == 3);
        assert!(settings(0x400, 1, ABSENT, 1).is_none());
        assert!(settings(0x440, MAX_TIME, ABSENT, 1).is_none());
    }
    #[test]
    fn changes_require_a_live_folder_and_a_valid_name() {
        use FolderAction::*;
        assert_eq!(folder_action(0, 0, -1, -1, 48), Some(Create));
        assert_eq!(folder_action(0, 0, -1, -1, 49), Some(InvalidName));
        assert_eq!(folder_action(1, 1, 1, -1, 0), Some(Missing));
        assert_eq!(folder_action(1, 1, 0, -1, -1), Some(Update));
        assert_eq!(folder_action(2, 1, -1, -1, -1), Some(Skip));
        assert_eq!(folder_action(3, 3, 0, 1, -1), Some(Reorder));
        assert_eq!(folder_action(3, 3, 0, 3, -1), Some(Skip));
    }
    #[test]
    fn membership_keeps_first_nonempty_exact_identifiers() {
        let mut output = [0; 6];
        let units = [65, 0xd800, 65, 0xdc00, 0xd800];
        assert_eq!(
            member_ordinals(&units, &[1, 1, 2, 3, 4, 5], &mut output),
            Some(3)
        );
        assert_eq!(&output[..3], &[0, 2, 4]);
        assert_eq!(member_ordinals(&units, &[3, 1, 5], &mut output), None);
        assert_eq!(member_ordinals(&units, &[3, 6], &mut output), None);
    }
}
