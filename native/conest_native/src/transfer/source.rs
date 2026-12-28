//! A private spool has one read-only descriptor for its lifetime. Only the
//! local controller registers paths. A worker can request a block by token
//! and index, never a path or an arbitrary byte range.

use std::{
    collections::HashMap,
    ffi::c_void,
    fs::{self, File, Metadata},
    io::{Read, Seek, SeekFrom},
    path::{Component, Path, PathBuf},
    sync::{Arc, LazyLock, Mutex},
};

use conest_core::transfer::BlockLayout;

const MAX_SOURCES: usize = 256;
const MAX_PATH_BYTES: usize = 32 * 1024;

#[derive(Default)]
struct Sources {
    last_id: usize,
    active: HashMap<usize, Arc<Source>>,
}

static SOURCES: LazyLock<Mutex<Sources>> = LazyLock::new(Default::default);

struct Source {
    path: PathBuf,
    layout: BlockLayout,
    reader: Mutex<Option<Reader>>,
}

struct Reader {
    file: File,
    initial: Metadata,
    position: Option<u64>,
}

fn unchanged(initial: &Metadata, current: &Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if initial.dev() != current.dev() || initial.ino() != current.ino() {
            return false;
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if initial.creation_time() != current.creation_time() {
            return false;
        }
    }
    current.is_file()
        && initial.len() == current.len()
        && initial
            .modified()
            .is_ok_and(|time| current.modified().ok() == Some(time))
}

impl Source {
    fn read(&self, index: u32, payload: &mut [u8]) -> Option<()> {
        let range = self.layout.range(index)?;
        if range.len as usize != payload.len() {
            return None;
        }
        let mut reader = self.reader.lock().ok()?;
        let current = fs::symlink_metadata(&self.path).ok()?;
        if !current.is_file() || current.len() != self.layout.size() {
            return None;
        }
        if reader.is_none() {
            let file = File::open(&self.path).ok()?;
            let initial = file.metadata().ok()?;
            if !unchanged(&current, &initial) {
                return None;
            }
            *reader = Some(Reader {
                file,
                initial,
                position: Some(0),
            });
        }
        let reader = reader.as_mut()?;
        if !unchanged(&reader.initial, &current) {
            return None;
        }
        // An interrupted seek/read invalidates any cached cursor.
        if reader.position.take() != Some(range.offset) {
            reader.file.seek(SeekFrom::Start(range.offset)).ok()?;
        }
        reader.file.read_exact(payload).ok()?;
        if !unchanged(&reader.initial, &reader.file.metadata().ok()?) {
            return None;
        }
        reader.position = Some(range.offset + range.len as u64);
        Some(())
    }
}

pub(super) fn read(id: usize, index: u32, payload: &mut [u8]) -> bool {
    // Drop the table lock before touching the filesystem. Release can race
    // with an isolate closing while the native read is still in progress.
    let source = SOURCES.lock().ok().and_then(|s| s.active.get(&id).cloned());
    source.is_some_and(|s| s.read(index, payload).is_some())
}

fn reserve(path: &Path, layout: BlockLayout) -> Option<usize> {
    if !path.is_absolute() || path.components().any(|c| c == Component::ParentDir) {
        return None;
    }
    let mut sources = SOURCES.lock().ok()?;
    if sources.active.len() == MAX_SOURCES {
        return None;
    }
    let id = sources.last_id.checked_add(1)?;
    sources.last_id = id;
    sources.active.insert(
        id,
        Arc::new(Source {
            path: path.to_owned(),
            layout,
            reader: Mutex::new(None),
        }),
    );
    Some(id)
}

/// Register one locally selected, immutable private spool. No filesystem
/// access occurs until a block is requested on a worker isolate.
///
/// # Safety
/// `path` must reference `len` readable bytes during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_attachment_source_reserve_v2(
    path: *const u8,
    len: usize,
    size: u64,
    block_size: u32,
) -> usize {
    if path.is_null() || !(1..=MAX_PATH_BYTES).contains(&len) {
        return 0;
    }
    let Some(layout) = BlockLayout::new(size, block_size) else {
        return 0;
    };
    // SAFETY: bounded UTF-8 bytes retained only for this call.
    let Ok(path) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(path, len) }) else {
        return 0;
    };
    if path.contains('\0') {
        return 0;
    }
    reserve(Path::new(path), layout).unwrap_or_default()
}

/// Compatible with Dart NativeFinalizer. The token is an opaque integer,
/// never dereferenced or recycled. A repeated release is harmless.
#[unsafe(no_mangle)]
pub extern "C" fn conest_attachment_source_release_v2(token: *mut c_void) {
    let removed = SOURCES
        .lock()
        .ok()
        .and_then(|mut s| s.active.remove(&(token as usize)));
    drop(removed);
}

#[cfg(test)]
mod tests {
    use super::*;
    use conest_core::transfer::ATTACHMENT_BLOCK_SIZE as BLOCK;

    fn temporary(label: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "conest-spool-{label}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }

    fn release(id: usize) {
        conest_attachment_source_release_v2(std::ptr::without_provenance_mut(id));
    }

    #[test]
    fn reads_tail_first_retries_and_reopens_without_reusing_a_closed_token() {
        let path = temporary("read");
        let layout = BlockLayout::new(BLOCK as u64 + 3, BLOCK).unwrap();
        let id = reserve(&path, layout).unwrap();
        let mut tail = [0; 3];
        assert!(!read(id, 1, &mut tail));
        let mut data = vec![7; BLOCK as usize];
        data.extend_from_slice(b"end");
        fs::write(&path, &data).unwrap();
        assert!(!read(id, 0, &mut tail));
        assert!(!read(id, 2, &mut tail));
        assert!(read(id, 1, &mut tail));
        assert_eq!(&tail, b"end");
        let mut full = vec![0; BLOCK as usize];
        assert!(read(id, 0, &mut full));
        assert_eq!(full, &data[..BLOCK as usize]);
        assert!(read(id, 1, &mut tail));
        assert_eq!(&tail, b"end");
        release(id);
        release(id);
        let new_id = reserve(&path, layout).unwrap();
        assert_ne!(id, new_id);
        assert!(!read(id, 1, &mut tail));
        assert!(read(new_id, 1, &mut tail));
        fs::write(&path, b"wrong size").unwrap();
        assert!(!read(new_id, 1, &mut tail));
        release(new_id);
        fs::remove_file(path).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlinks_and_same_length_replacements() {
        let path = temporary("path");
        let replacement = temporary("replacement");
        let layout = BlockLayout::new(4, BLOCK).unwrap();
        fs::write(&path, b"file").unwrap();
        fs::write(&replacement, b"next").unwrap();
        let id = reserve(&path, layout).unwrap();
        let mut data = [0; 4];
        assert!(read(id, 0, &mut data));
        fs::rename(&replacement, &path).unwrap();
        assert!(!read(id, 0, &mut data));
        assert_eq!(&data, b"file");
        release(id);
        std::os::unix::fs::symlink(&path, &replacement).unwrap();
        let linked = reserve(&replacement, layout).unwrap();
        assert!(!read(linked, 0, &mut data));
        release(linked);
        fs::remove_file(replacement).unwrap();
        fs::remove_file(path).unwrap();
    }
}
