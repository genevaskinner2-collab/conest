use conest_core::cache_inventory::{self, KEY, LIMIT};
use std::path::Path;
use std::slice;

/// Read-only cache inspection for a background isolate. No paths or buffers
/// are retained. Individual inaccessible files always produce a zero.
///
/// # Safety
/// Caller supplies root_len UTF-8 bytes, count consecutive 64-byte keys,
/// count aligned lengths and count disjoint writable result bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_cache_inventory_v1(
    root: *const u8,
    root_len: u32,
    names: *const u8,
    expected: *const i64,
    count: u32,
    available: *mut u8,
) -> i32 {
    let count = count as usize;
    if root.is_null()
        || !(1..=32768).contains(&root_len)
        || count == 0
        || count > LIMIT
        || names.is_null()
        || expected.is_null()
        || !expected.is_aligned()
        || available.is_null()
    {
        return -1;
    }
    let root = unsafe { slice::from_raw_parts(root, root_len as usize) };
    let Ok(root) = std::str::from_utf8(root) else {
        return -1;
    };
    if root.as_bytes().contains(&0) {
        return -1;
    }
    let root = Path::new(root);
    let ok = cache_inventory::probe(
        unsafe { slice::from_raw_parts(names, count * KEY) },
        unsafe { slice::from_raw_parts(expected, count) },
        unsafe { slice::from_raw_parts_mut(available, count) },
        |key| {
            let meta = root.join(key).symlink_metadata().ok()?;
            meta.is_file().then(|| meta.len())
        },
    );
    if ok { 0 } else { -1 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr;

    #[test]
    fn rejects_bad_arrays_before_opening_files() {
        let root = b".";
        let names = [b'0'; KEY];
        let mut out = 2;
        for (dir, length, count) in [
            (ptr::null(), 1, 1),
            (root.as_ptr(), 0, 1),
            (root.as_ptr(), 32769, 1),
            (root.as_ptr(), 1, 0),
            (root.as_ptr(), 1, 513),
            (b"\x00".as_ptr(), 1, 1),
            (b"\xff".as_ptr(), 1, 1),
        ] {
            assert_eq!(
                unsafe {
                    conest_cache_inventory_v1(dir, length, names.as_ptr(), &1, count, &mut out)
                },
                -1
            );
            assert_eq!(out, 2);
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_cache_retention_v1(
    flags: u8,
    age_us: i64,
    used: i64,
    free: i64,
    reserve: i64,
) -> i32 {
    use cache_inventory::{CacheEntry, Retention::*};
    if flags & !63 != 0 {
        return -1;
    }
    let entry = CacheEntry {
        android: flags & 1 != 0,
        manual: flags & 2 != 0,
        pinned: flags & 4 != 0,
        archived: flags & 8 != 0,
        active: flags & 16 != 0,
        incomplete: flags & 32 != 0,
        age_us,
        used,
        free,
        reserve,
    };
    match entry.retention() {
        Keep => 0,
        Evict => 1,
        Pinned => 2,
        Archived => 3,
        Active => 4,
        Partial => 5,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_cache_startup_v1(flags: u8, modified_us: i64, before_us: i64) -> i32 {
    use cache_inventory::{StartupAction::*, StartupFile};
    if flags & 128 != 0 {
        return -1;
    }
    let file = StartupFile {
        managed: flags & 1 != 0,
        cache: flags & 2 != 0,
        claimed: flags & 4 != 0,
        reserved: flags & 8 != 0,
        temporary: flags & 16 != 0,
        retired: flags & 32 != 0,
        modified_us: (flags & 64 != 0).then_some(modified_us),
    };
    match file.action(before_us) {
        Keep => 0,
        Verify => 1,
        Inspect => 2,
        Purge => 3,
    }
}
