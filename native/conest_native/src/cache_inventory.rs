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
