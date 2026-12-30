//! A private spool has one read-only descriptor for its lifetime. Only the
//! local controller registers paths. A worker can request a block by token
//! and index, never a path or an arbitrary byte range.

use std::{
    collections::HashMap,
    ffi::c_void,
    fs::{self, File, Metadata, OpenOptions},
    io::{Read, Seek, SeekFrom},
    path::{Component, Path, PathBuf},
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};

use conest_core::transfer::BlockLayout;
use sha2::{Digest, Sha256};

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
    expected: Option<[u8; 32]>,
}

struct Reader {
    file: File,
    initial: Metadata,
    position: Option<u64>,
    hashes: Option<Vec<[u8; 32]>>,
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
    fn read(&self, index: u32, payload: &mut [u8]) -> Option<Option<[u8; 32]>> {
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
            *reader = Some(if let Some(expected) = &self.expected {
                verified_reader(&self.path, self.layout, expected)?
            } else {
                let file = File::open(&self.path).ok()?;
                let initial = file.metadata().ok()?;
                if !unchanged(&current, &initial) {
                    return None;
                }
                Reader {
                    file,
                    initial,
                    position: Some(0),
                    hashes: None,
                }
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
        let hash = if let Some(hashes) = &reader.hashes {
            let expected = *hashes.get(index as usize)?;
            if Sha256::digest(&*payload).as_slice() != expected {
                return None;
            }
            Some(expected)
        } else {
            None
        };
        reader.position = Some(range.offset + range.len as u64);
        Some(hash)
    }
}

pub(super) fn read(id: usize, index: u32, payload: &mut [u8]) -> bool {
    // Drop the table lock before touching the filesystem. Release can race
    // with an isolate closing while the native read is still in progress.
    let source = SOURCES.lock().ok().and_then(|s| s.active.get(&id).cloned());
    source.is_some_and(|s| s.read(index, payload).is_some())
}

fn reserve(path: &Path, layout: BlockLayout) -> Option<usize> {
    register(Source {
        path: path.to_owned(),
        layout,
        reader: Mutex::new(None),
        expected: None,
    })
}

fn register(source: Source) -> Option<usize> {
    let path = &source.path;
    if !path.is_absolute() || path.components().any(|c| c == Component::ParentDir) {
        return None;
    }
    let mut sources = SOURCES.lock().ok()?;
    if sources.active.len() == MAX_SOURCES {
        return None;
    }
    let id = sources.last_id.checked_add(1)?;
    sources.last_id = id;
    sources.active.insert(id, Arc::new(source));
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

const MAX_VERIFIED_SIZE: u64 = 30 * 1024 * 1024;
static VERIFYING: AtomicUsize = AtomicUsize::new(0);

struct Verifying;
impl Verifying {
    fn enter() -> Option<Self> {
        VERIFYING
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| {
                (n < 2).then_some(n + 1)
            })
            .ok()?;
        Some(Self)
    }
}
impl Drop for Verifying {
    fn drop(&mut self) {
        VERIFYING.fetch_sub(1, Ordering::Release);
    }
}

fn verified_reader(path: &Path, layout: BlockLayout, expected: &[u8; 32]) -> Option<Reader> {
    let _admission = Verifying::enter()?;
    if layout.size() > MAX_VERIFIED_SIZE
        || !path.is_absolute()
        || path.components().any(|c| c == Component::ParentDir)
    {
        return None;
    }
    let before = fs::symlink_metadata(path).ok()?;
    if !before.is_file() || before.len() != layout.size() {
        return None;
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // A cache-path replacement must not turn a worker open into a
        // symlink traversal or a blocking FIFO open.
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let mut file = options.open(path).ok()?;
    let initial = file.metadata().ok()?;
    if !unchanged(&before, &initial) {
        return None;
    }
    let mut whole = Sha256::new();
    let mut pieces = Vec::new();
    let mut offset = 0;
    for index in 0..layout.count() {
        let range = layout.range(index)?;
        let mut bytes = vec![0; range.len as usize];
        file.read_exact(&mut bytes).ok()?;
        whole.update(&bytes);
        pieces.push(Sha256::digest(&bytes).into());
        offset += range.len as u64;
    }
    if offset != layout.size()
        || whole.finalize().as_slice() != expected
        || !unchanged(&initial, &file.metadata().ok()?)
        || !unchanged(&initial, &fs::symlink_metadata(path).ok()?)
    {
        return None;
    }
    Some(Reader {
        file,
        initial,
        position: Some(offset),
        hashes: Some(pieces),
    })
}

/// Register the original file offer's expected hash for one local cache
/// selection. No filesystem IO occurs until worker preparation or read.
/// Existing spool registration is unchanged.
///
/// # Safety
/// Path references len readable UTF-8 bytes; expected references 32 bytes.
/// No pointer is retained. Release the returned token with source_release_v2.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_attachment_verified_source_v1(
    path: *const u8,
    len: usize,
    size: u64,
    block_size: u32,
    expected: *const u8,
) -> usize {
    if path.is_null()
        || expected.is_null()
        || !(1..=MAX_PATH_BYTES).contains(&len)
        || !(1..=MAX_VERIFIED_SIZE).contains(&size)
    {
        return 0;
    }
    let Some(layout) = BlockLayout::new(size, block_size) else {
        return 0;
    };
    let Ok(path) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(path, len) }) else {
        return 0;
    };
    if path.contains('\0') {
        return 0;
    }
    let expected: [u8; 32] = unsafe { std::slice::from_raw_parts(expected, 32) }
        .try_into()
        .unwrap();
    register(Source {
        path: Path::new(path).to_owned(),
        layout,
        expected: Some(expected),
        reader: Mutex::new(None),
    })
    .unwrap_or_default()
}

/// Validate the whole selected file without publishing a block. Worker only.
/// The controller owns the finalizable token before this operation begins.
#[unsafe(no_mangle)]
pub extern "C" fn conest_attachment_verified_prepare_v1(id: usize) -> bool {
    let source = SOURCES.lock().ok().and_then(|s| s.active.get(&id).cloned());
    source
        .and_then(|source| {
            let expected = source.expected.as_ref()?;
            let mut reader = source.reader.lock().ok()?;
            if reader.is_none() {
                *reader = Some(verified_reader(&source.path, source.layout, expected)?);
            }
            let reader = reader.as_ref()?;
            unchanged(&reader.initial, &fs::symlink_metadata(&source.path).ok()?).then_some(())
        })
        .is_some()
}

/// Read one verified plaintext block and its independently established hash.
/// Output is hash[32] followed by exactly one block. Failed calls zero output.
/// A plain private-spool token never authorizes this operation. Worker only.
///
/// # Safety
/// Frame is initialized and exclusively writable for len bytes. No pointer
/// is retained; source ownership and consent must also be rechecked by caller.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_attachment_verified_read_v1(
    id: usize,
    index: u32,
    frame: *mut u8,
    len: usize,
) -> bool {
    if frame.is_null() || !(33..=32 + 4 * 1024 * 1024).contains(&len) {
        return false;
    }
    let frame = unsafe { std::slice::from_raw_parts_mut(frame, len) };
    let source = SOURCES.lock().ok().and_then(|s| s.active.get(&id).cloned());
    let result = source.and_then(|source| {
        source.expected.as_ref()?;
        let expected = source.read(index, &mut frame[32..])??;
        frame[..32].copy_from_slice(&expected);
        Some(())
    });
    if result.is_none() {
        frame.fill(0);
    }
    result.is_some()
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
mod verified_tests {
    use super::*;
    use std::io::Write;
    const BLOCK: u32 = 128 * 1024;

    // Each test using open() shares the same two preparation permits. Keep
    // other fixtures out while one case fills or inspects that budget.
    // Individual operations within a case still use the real admission.
    fn verification_fixture() -> std::sync::MutexGuard<'static, ()> {
        static TURN: Mutex<()> = Mutex::new(());
        TURN.lock().unwrap_or_else(|error| error.into_inner())
    }

    struct Temporary(PathBuf);
    impl Drop for Temporary {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }
    fn fixture(size: usize) -> (Temporary, Vec<u8>, [u8; 32]) {
        let path = std::env::temp_dir().join(format!(
            "conest-verified-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let bytes: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
        fs::write(&path, &bytes).unwrap();
        let hash = Sha256::digest(&bytes).into();
        (Temporary(path), bytes, hash)
    }
    fn open(path: &Path, size: usize, hash: &[u8; 32]) -> usize {
        let path = path.to_str().unwrap().as_bytes();
        let id = unsafe {
            conest_attachment_verified_source_v1(
                path.as_ptr(),
                path.len(),
                size as u64,
                BLOCK,
                hash.as_ptr(),
            )
        };
        if id != 0 && !conest_attachment_verified_prepare_v1(id) {
            release(id);
            return 0;
        }
        id
    }
    fn release(id: usize) {
        conest_attachment_source_release_v2(std::ptr::without_provenance_mut(id));
    }
    fn fetch(id: usize, index: u32, length: usize) -> (bool, Vec<u8>) {
        let mut frame = vec![231; 32 + length];
        let ok = unsafe {
            conest_attachment_verified_read_v1(id, index, frame.as_mut_ptr(), frame.len())
        };
        (ok, frame)
    }

    #[test]
    fn verified_reader_keeps_hashes_and_exact_tail() {
        let _turn = verification_fixture();
        let (file, bytes, hash) = fixture(BLOCK as usize + 3);
        let id = open(&file.0, bytes.len(), &hash);
        assert_ne!(id, 0);
        let (ok, frame) = fetch(id, 1, 3);
        assert!(ok);
        assert_eq!(&frame[32..], &bytes[BLOCK as usize..]);
        assert_eq!(
            &frame[..32],
            Sha256::digest(&bytes[BLOCK as usize..]).as_slice()
        );
        let (ok, frame) = fetch(id, 0, BLOCK as usize);
        assert!(ok);
        assert_eq!(&frame[32..], &bytes[..BLOCK as usize]);
        release(id);
    }
    #[test]
    fn wrong_whole_hash_never_registers_a_readable_source() {
        let _turn = verification_fixture();
        let (file, bytes, mut hash) = fixture(17);
        hash[0] ^= 1;
        assert_eq!(open(&file.0, bytes.len(), &hash), 0);
        assert_eq!(VERIFYING.load(Ordering::Acquire), 0);
    }
    #[test]
    fn a_plain_spool_cannot_enter_the_verified_read_boundary() {
        let (file, bytes, _) = fixture(17);
        let id = reserve(
            &file.0,
            BlockLayout::new(bytes.len() as u64, BLOCK).unwrap(),
        )
        .unwrap();
        let (ok, frame) = fetch(id, 0, bytes.len());
        assert!(!ok && frame.iter().all(|b| *b == 0));
        release(id);
    }
    #[test]
    fn changed_bytes_are_rejected_even_with_restored_modification_time() {
        let _turn = verification_fixture();
        let (file, bytes, hash) = fixture(37);
        let id = open(&file.0, bytes.len(), &hash);
        let time = fs::metadata(&file.0).unwrap().modified().unwrap();
        let mut writer = OpenOptions::new().write(true).open(&file.0).unwrap();
        writer.write_all(&[255]).unwrap();
        writer
            .set_times(std::fs::FileTimes::new().set_modified(time))
            .unwrap();
        let (ok, frame) = fetch(id, 0, bytes.len());
        assert!(!ok && frame.iter().all(|b| *b == 0));
        release(id);
    }
    #[test]
    fn truncation_and_path_replacement_close_the_read() {
        let _turn = verification_fixture();
        let (file, bytes, hash) = fixture(37);
        let id = open(&file.0, bytes.len(), &hash);
        OpenOptions::new()
            .write(true)
            .open(&file.0)
            .unwrap()
            .set_len(4)
            .unwrap();
        assert!(!fetch(id, 0, bytes.len()).0);
        release(id);
        fs::write(&file.0, &bytes).unwrap();
        let id = open(&file.0, bytes.len(), &hash);
        let moved = file.0.with_extension("previous");
        fs::rename(&file.0, &moved).unwrap();
        fs::write(&file.0, &bytes).unwrap();
        assert!(!fetch(id, 0, bytes.len()).0);
        release(id);
        fs::remove_file(moved).unwrap();
    }
    #[test]
    fn release_and_invalid_ranges_do_not_publish_old_data() {
        let _turn = verification_fixture();
        let (file, bytes, hash) = fixture(37);
        let id = open(&file.0, bytes.len(), &hash);
        for (index, length) in [(0, 36), (1, 37), (u32::MAX, 37)] {
            let (ok, frame) = fetch(id, index, length);
            assert!(!ok && frame.iter().all(|b| *b == 0));
        }
        release(id);
        release(id);
        assert!(!fetch(id, 0, bytes.len()).0);
        let next = open(&file.0, bytes.len(), &hash);
        assert!(next > id);
        release(next);
    }
    #[test]
    fn size_and_preparation_budgets_are_bounded() {
        let _turn = verification_fixture();
        let (file, _, hash) = fixture(17);
        assert_eq!(open(&file.0, (MAX_VERIFIED_SIZE + 1) as usize, &hash), 0);
        assert_eq!(open(&file.0, 0, &hash), 0);
        let first = Verifying::enter().unwrap();
        let second = Verifying::enter().unwrap();
        assert_eq!(open(&file.0, 17, &hash), 0);
        drop((first, second));
        let id = open(&file.0, 17, &hash);
        assert_ne!(id, 0);
        release(id);
    }
    #[cfg(unix)]
    #[test]
    fn a_symbolic_cache_path_is_not_registered() {
        let _turn = verification_fixture();
        let (file, bytes, hash) = fixture(17);
        let link = Temporary(file.0.with_extension("link"));
        std::os::unix::fs::symlink(&file.0, &link.0).unwrap();
        assert_eq!(open(&link.0, bytes.len(), &hash), 0);
    }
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
