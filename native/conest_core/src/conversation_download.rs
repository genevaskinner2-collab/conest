//! Automatic attachment admission after transport and membership checks.
//! Only the MIME prefix, byte count and local policy enter this decision.

const MIB: i64 = 1 << 20;
const VOICE: u8 = 1;
const AS_FILE: u8 = 2;
const GROUP: u8 = 4;
const LAN: u8 = 8;
const VERIFIED: u8 = 16;
const CONFIGURED: u8 = 32;
const ENABLED: u8 = 64;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Category {
    Photo,
    Video,
    Voice,
    Music,
    File,
}

#[derive(Debug, Eq, PartialEq)]
pub struct Admission {
    pub category: Category,
    pub allowed: bool,
}

// Presets predate the separate voice/file metadata and match lowercase
// MIME prefixes exactly. Columns are photo, video, audio and document.
fn preset_limit(preset: u8, network: u8, prefix: &[u8]) -> i64 {
    let limits = match (preset, network) {
        (0, 0) => [2, 0, 2, 1],
        (1, 0) => [10, 20, 10, 5],
        (1, 1) => [2, 5, 5, 1],
        (2, 0) => [50, 100, 50, 50],
        (2, 1) => [10, 20, 20, 10],
        (2, 2) => [1, 0, 0, 0],
        _ => return 0,
    };
    let column = match prefix {
        b"image/" => 0,
        b"video/" => 1,
        b"audio/" => 2,
        _ => 3,
    };
    limits[column] * MIB
}

/// The prefix is the first six ASCII bytes, low byte first, or zero for
/// unknown media. A group manifest must already allow automatic download.
pub fn admit(
    prefix: u64,
    bytes: i64,
    preset: u8,
    network: u8,
    flags: u8,
    limits: [u32; 5],
) -> Option<Admission> {
    if prefix >> 48 != 0
        || flags >= 128
        || preset > 3
        || network > 3
        || limits.iter().any(|&limit| limit > 1 << 31)
    {
        return None;
    }
    let raw = prefix.to_le_bytes();
    let mime = &raw[..6];
    let category = if flags & AS_FILE != 0 {
        Category::File
    } else if flags & VOICE != 0 {
        Category::Voice
    } else if mime.eq_ignore_ascii_case(b"image/") {
        Category::Photo
    } else if mime.eq_ignore_ascii_case(b"video/") {
        Category::Video
    } else if mime.eq_ignore_ascii_case(b"audio/") {
        Category::Music
    } else {
        Category::File
    };
    let group = flags & GROUP != 0;
    let configured = flags & CONFIGURED != 0;
    let allowed = if flags & VERIFIED == 0 || bytes <= 0 {
        false
    } else if group && !configured {
        // Legacy group profiles only imposed the manifest restriction.
        true
    } else if network == 3 {
        false
    } else if configured && (network == 0 || (group && flags & LAN != 0)) {
        flags & ENABLED != 0 && bytes <= i64::from(limits[category as usize])
    } else {
        bytes <= preset_limit(preset, network, mime)
    };
    Some(Admission { category, allowed })
}

#[cfg(test)]
mod tests {
    use super::*;

    const IMAGE: u64 = u64::from_le_bytes(*b"image/\0\0");
    const VIDEO: u64 = u64::from_le_bytes(*b"video/\0\0");
    const AUDIO: u64 = u64::from_le_bytes(*b"audio/\0\0");
    const MIXED: u64 = u64::from_le_bytes(*b"AuDiO/\0\0");
    const CUSTOM: u8 = VERIFIED | CONFIGURED | ENABLED;

    #[test]
    fn configured_metadata_precedes_normalized_mime() {
        let limits = [1, 2, 3, 4, 5];
        for (prefix, flags, category) in [
            (IMAGE, 0, Category::Photo),
            (VIDEO, 0, Category::Video),
            (MIXED, 0, Category::Music),
            (AUDIO, VOICE, Category::Voice),
            (IMAGE, AS_FILE | VOICE, Category::File),
            (0, 0, Category::File),
        ] {
            let cap = i64::from(limits[category as usize]);
            for bytes in [-1, 0, cap, cap + 1, i64::MAX] {
                let result = admit(prefix, bytes, 3, 0, CUSTOM | flags, limits).unwrap();
                assert_eq!(result.category, category);
                assert_eq!(result.allowed, bytes == cap);
            }
        }
        assert!(
            admit(0, 1 << 31, 0, 0, CUSTOM, [1 << 31; 5])
                .unwrap()
                .allowed
        );
        assert!(!admit(0, 1, 2, 0, CUSTOM ^ ENABLED, limits).unwrap().allowed);
    }

    #[test]
    fn group_lan_and_preference_compatibility() {
        let allowed = |network, flags| admit(VIDEO, 1, 3, network, flags, [1; 5]).unwrap().allowed;
        assert!(allowed(3, VERIFIED | GROUP));
        assert!(!allowed(3, CUSTOM | GROUP | LAN));
        assert!(allowed(1, CUSTOM | GROUP | LAN));
        assert!(!allowed(1, CUSTOM | GROUP));
        assert!(!allowed(1, CUSTOM | LAN));
        assert!(!allowed(0, GROUP));
        assert!(!allowed(0, CUSTOM ^ VERIFIED));
    }

    #[test]
    fn legacy_media_stays_case_sensitive_and_metered_links_use_presets() {
        let allowed = |mime, size, preset, network, flags| {
            admit(mime, size, preset, network, flags, [0; 5])
                .unwrap()
                .allowed
        };
        assert!(allowed(AUDIO, 2 * MIB, 0, 0, VERIFIED | AS_FILE));
        assert!(!allowed(MIXED, 2 * MIB, 0, 0, VERIFIED));
        assert!(allowed(VIDEO, 5 * MIB, 1, 1, CUSTOM | VOICE));
        assert!(!allowed(VIDEO, 5 * MIB + 1, 1, 1, CUSTOM | VOICE));
        assert!(allowed(IMAGE, MIB, 2, 2, CUSTOM));
        assert!(!allowed(IMAGE, MIB + 1, 2, 2, CUSTOM));
        assert!(!allowed(IMAGE, 1, 2, 3, CUSTOM));
    }
}
