//! Content-addressed attachment inventory. Repeated names are contiguous,
//! so one observation answers all references, including conflicting lengths.

pub const LIMIT: usize = 512;
pub const KEY: usize = 64;

pub fn probe(
    names: &[u8],
    expected: &[i64],
    available: &mut [u8],
    mut observe: impl FnMut(&str) -> Option<u64>,
) -> bool {
    if expected.len() > LIMIT
        || expected.len() != available.len()
        || names.len() != KEY * expected.len()
    {
        return false;
    }
    let mut previous = "";
    let mut length = None;
    for ((name, &size), out) in names
        .as_chunks::<KEY>()
        .0
        .iter()
        .zip(expected)
        .zip(available)
    {
        *out = 0;
        if size < 0 {
            continue;
        }
        let Ok(name) = std::str::from_utf8(name) else {
            continue;
        };
        if name != previous {
            if !name.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
                continue;
            }
            length = observe(name);
            previous = name;
        }
        *out = u8::from(length == Some(size as u64));
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn one_observation_per_key_and_no_path_input() {
        let names = [
            b'a', b'a', b'b', b'c', b'd', b'e', b'/', b'.', 0xff, b'F', 0,
        ]
        .map(|b| [b; KEY])
        .concat();
        let mut calls = Vec::new();
        let mut out = [2; 11];
        assert!(probe(
            &names,
            &[11, 12, 0, 7, 0, -1, 0, 0, 0, 0, 0],
            &mut out,
            |key| {
                let b = key.as_bytes()[0];
                calls.push(b);
                match b {
                    b'a' => Some(12),
                    b'b' => Some(0),
                    b'c' => Some(8),
                    _ => None,
                }
            }
        ));
        assert_eq!(calls, b"abcd");
        assert_eq!(out, [0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0]);
    }

    #[test]
    fn refuses_inconsistent_and_excess_rows_before_io() {
        for (len, count, space) in [
            (0, 1, 1),
            (64, 1, 0),
            (KEY * (LIMIT + 1), LIMIT + 1, LIMIT + 1),
        ] {
            assert!(!probe(
                &vec![b'a'; len],
                &vec![1; count],
                &mut vec![0; space],
                |_| unreachable!()
            ));
        }
    }
}

/// A single physical object may have many references, including old id-
/// based aliases. The owner resolves those references again at handoff.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Retention {
    Keep,
    Evict,
    Pinned,
    Archived,
    Active,
    Partial,
}

#[derive(Clone, Copy, Debug)]
pub struct CacheEntry {
    pub android: bool,
    pub manual: bool,
    pub pinned: bool,
    pub archived: bool,
    pub active: bool,
    pub incomplete: bool,
    pub age_us: i64,
    pub used: i64,
    pub free: i64,
    pub reserve: i64,
}

impl CacheEntry {
    pub fn retention(self) -> Retention {
        use Retention::*;
        if self.pinned {
            return Pinned;
        }
        if self.archived {
            return Archived;
        }
        if self.active {
            return Active;
        }
        if self.incomplete {
            return Partial;
        }
        if self.used < 0 || self.reserve < 0 || self.free < 0 {
            return Keep;
        }
        let (days, gib) = if self.android {
            (30_i64, 2_i64)
        } else {
            (90, 10)
        };
        if self.manual
            || self.age_us > days * 86_400_000_000
            || self.used > gib << 30
            || self.free < self.reserve
        {
            Evict
        } else {
            Keep
        }
    }
}

#[cfg(test)]
mod retention_tests {
    use super::{CacheEntry, Retention::*};

    fn cold() -> CacheEntry {
        CacheEntry {
            android: true,
            manual: false,
            pinned: false,
            archived: false,
            active: false,
            incomplete: false,
            age_us: 30 * 86_400_000_000,
            used: 2 << 30,
            free: 8,
            reserve: 8,
        }
    }

    #[test]
    fn exact_age_capacity_and_reserve_boundaries_are_inclusive() {
        for android in [true, false] {
            let mut row = cold();
            row.android = android;
            if !android {
                row.age_us *= 3;
                row.used *= 5;
            }
            assert_eq!(row.retention(), Keep);
            row.age_us += 1;
            assert_eq!(row.retention(), Evict);
            row.age_us = -1;
            row.used += 1;
            assert_eq!(row.retention(), Evict);
            row.used = 0;
            row.free -= 1;
            assert_eq!(row.retention(), Evict);
            row.free = -1;
            assert_eq!(row.retention(), Keep);
        }
    }

    #[test]
    fn manual_requests_and_low_space_respect_all_protections() {
        let mut row = cold();
        row.manual = true;
        row.free = 0;
        assert_eq!(row.retention(), Evict);
        row.incomplete = true;
        assert_eq!(row.retention(), Partial);
        row.active = true;
        assert_eq!(row.retention(), Active);
        row.archived = true;
        assert_eq!(row.retention(), Archived);
        row.pinned = true;
        assert_eq!(row.retention(), Pinned);
    }
}

/// Startup separates a content claim (requires a matching length) from
/// an app-owned partial, a private spool or a schedule still using a path.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum StartupAction {
    Keep,
    Verify,
    Inspect,
    Purge,
}

#[derive(Clone, Copy, Debug)]
pub struct StartupFile {
    pub managed: bool,
    pub cache: bool,
    pub claimed: bool,
    pub reserved: bool,
    pub temporary: bool,
    pub retired: bool,
    pub modified_us: Option<i64>,
}

impl StartupFile {
    pub fn action(self, before_us: i64) -> StartupAction {
        use StartupAction::*;
        if !self.managed {
            return Keep;
        }
        if self.claimed {
            return if self.cache && !self.temporary {
                Verify
            } else {
                Keep
            };
        }
        if self.reserved {
            return Keep;
        }
        match self.modified_us {
            None => Inspect,
            Some(time) if self.temporary || self.retired || time <= before_us => Purge,
            _ => Keep,
        }
    }
}

#[cfg(test)]
mod startup_tests {
    use super::{StartupAction::*, StartupFile};

    #[test]
    fn current_ownership_beats_legacy_retirement() {
        let mut file = StartupFile {
            managed: true,
            cache: true,
            claimed: true,
            reserved: true,
            temporary: false,
            retired: true,
            modified_us: Some(5),
        };
        assert_eq!(file.action(7), Verify);
        file.cache = false;
        assert_eq!(file.action(7), Keep);
        file.claimed = false;
        file.temporary = true;
        assert_eq!(file.action(7), Keep);
        file.reserved = false;
        assert_eq!(file.action(7), Purge);
        file.managed = false;
        assert_eq!(file.action(7), Keep);
    }

    #[test]
    fn no_age_or_size_assumptions_on_unobserved_files() {
        let mut file = StartupFile {
            managed: true,
            cache: true,
            claimed: false,
            reserved: false,
            temporary: false,
            retired: false,
            modified_us: None,
        };
        assert_eq!(file.action(7), Inspect);
        file.modified_us = Some(8);
        assert_eq!(file.action(7), Keep);
        file.modified_us = Some(7);
        assert_eq!(file.action(7), Purge);
        file.modified_us = Some(9);
        file.retired = true;
        assert_eq!(file.action(7), Purge);
        file.modified_us = None;
        assert_eq!(file.action(7), Inspect);
    }
}
