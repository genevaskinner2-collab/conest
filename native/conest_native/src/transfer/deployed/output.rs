//! Optional private-spool output ownership. An admitted caller holds an
//! opaque ticket until it abandons the request or takes the sealed view.
//! No file path or caller pointer crosses the isolate boundary.

use std::{
    collections::HashMap,
    ffi::c_void,
    sync::{LazyLock, Mutex},
};

use super::{AEAD_TAG_LEN, ATTACHMENT_LAN_BLOCK_SIZE, HASH, KEY, MAX_AAD, NONCE, PREFIX, SEAL};

const MAX_SLOTS: usize = 128;
const MAX_BYTES: usize = 64 * 1024 * 1024;
const MAX_OVERHEAD: usize = PREFIX + MAX_AAD + AEAD_TAG_LEN;
const KEY_NONCE: usize = KEY + NONCE;

enum State {
    Waiting,
    Working,
    Cancelled,
    Ready(Vec<u8>),
    Taken { _allocation: Vec<u8> },
}

#[derive(Default)]
struct Pool {
    last: usize,
    bytes: usize,
    slots: HashMap<usize, (usize, State)>,
}

impl Pool {
    fn reserve(&mut self, length: usize) -> Option<usize> {
        if !(1..=ATTACHMENT_LAN_BLOCK_SIZE as usize).contains(&length)
            || self.slots.len() >= MAX_SLOTS
            || self.bytes + length + MAX_OVERHEAD > MAX_BYTES
        {
            return None;
        }
        let id = self.last.checked_add(1)?;
        self.last = id;
        self.bytes += length + MAX_OVERHEAD;
        self.slots.insert(id, (length, State::Waiting));
        Some(id)
    }

    fn begin(&mut self, id: usize) -> Option<usize> {
        let (length, state) = self.slots.get_mut(&id)?;
        if !matches!(state, State::Waiting) {
            return None;
        }
        *state = State::Working;
        Some(*length)
    }

    fn finish(&mut self, id: usize, frame: Option<Vec<u8>>) -> bool {
        let Some((_, state)) = self.slots.get_mut(&id) else {
            return false;
        };
        match (state, frame) {
            (state @ State::Working, Some(data)) => {
                *state = State::Ready(data);
                true
            }
            (State::Cancelled | State::Working, _) => {
                self.remove(id);
                false
            }
            _ => false,
        }
    }

    fn take(&mut self, id: usize, expected: usize) -> Option<(*mut u8, [u8; HASH])> {
        let (length, state) = self.slots.get_mut(&id)?;
        if *length != expected || !matches!(state, State::Ready(_)) {
            return None;
        }
        let State::Ready(mut data) = std::mem::replace(state, State::Cancelled) else {
            unreachable!()
        };
        let mut hash = [0; HASH];
        hash.copy_from_slice(&data[KEY_NONCE..KEY_NONCE + HASH]);
        let start = data.len() - *length - AEAD_TAG_LEN;
        let output = data[start..].as_mut_ptr();
        // Moving the Vec doesn't move its allocation. No Rust access to
        // these bytes is permitted again until the caller releases it.
        *state = State::Taken { _allocation: data };
        Some((output, hash))
    }

    fn remove(&mut self, id: usize) {
        if let Some((length, _)) = self.slots.remove(&id) {
            self.bytes -= length + MAX_OVERHEAD;
        }
    }

    fn release(&mut self, id: usize) {
        match self.slots.get_mut(&id) {
            Some((_, state @ (State::Working | State::Cancelled))) => {
                // A worker still owns the allocation. Preserve its charge
                // until it returns, including during isolate shutdown.
                *state = State::Cancelled;
            }
            _ => self.remove(id),
        }
    }
}

static POOL: LazyLock<Mutex<Pool>> = LazyLock::new(Default::default);

/// Reserve metadata only. Zero selects the existing copying worker.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sealed_output_reserve_v1(length: usize) -> usize {
    POOL.lock()
        .ok()
        .and_then(|mut p| p.reserve(length))
        .unwrap_or_default()
}

/// # Safety
/// `header` references exactly `len` readable bytes for this call, in the
/// order key[32], nonce[24] and the original JSON associated data.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_sealed_output_apply_v1(
    id: usize,
    source: usize,
    index: u32,
    header: *const u8,
    len: usize,
) -> bool {
    let Some(length) = POOL.lock().ok().and_then(|mut p| p.begin(id)) else {
        return false;
    };
    let frame = (|| {
        if source == 0 || header.is_null() || !(KEY_NONCE + 1..=KEY_NONCE + MAX_AAD).contains(&len)
        {
            return None;
        }
        // SAFETY: the length is bounded above. No reference is retained.
        let header = unsafe { std::slice::from_raw_parts(header, len) };
        let aad = len - KEY_NONCE;
        let mut data = vec![0; PREFIX + aad + length + AEAD_TAG_LEN];
        data[..KEY_NONCE].copy_from_slice(&header[..KEY_NONCE]);
        data[PREFIX..PREFIX + aad].copy_from_slice(&header[KEY_NONCE..]);
        if super::transform(&mut data, aad, SEAL, source, index).is_none() {
            data.fill(0);
            return None;
        }
        data[..KEY_NONCE].fill(0);
        data[KEY_NONCE + HASH..PREFIX + aad].fill(0);
        Some(data)
    })();
    POOL.lock().is_ok_and(|mut p| p.finish(id, frame))
}

/// # Safety
/// `hash` must hold 32 writable bytes. A successful claim returns
/// `length + 16` bytes of ciphertext and tag. Claim exactly once and keep
/// the ticket until the last view of those bytes is unreachable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_sealed_output_take_v1(
    id: usize,
    length: usize,
    hash: *mut u8,
) -> *mut u8 {
    if hash.is_null() {
        return std::ptr::null_mut();
    }
    let Some((pointer, digest)) = POOL.lock().ok().and_then(|mut p| p.take(id, length)) else {
        return std::ptr::null_mut();
    };
    // SAFETY: a valid caller supplies a writable digest output.
    unsafe { hash.copy_from_nonoverlapping(digest.as_ptr(), HASH) };
    pointer
}

/// Cancel an outstanding ticket or free a previously claimed sealed view.
/// The opaque token is never dereferenced or recycled.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sealed_output_release_v1(token: *mut c_void) {
    if let Ok(mut pool) = POOL.lock() {
        pool.release(token.addr());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(length: usize) -> Vec<u8> {
        vec![7; PREFIX + 1 + length + AEAD_TAG_LEN]
    }

    #[test]
    fn a_private_spool_publishes_only_the_original_tagged_wire_bytes() {
        use super::super::source::{
            conest_attachment_source_release_v2, conest_attachment_source_reserve_v2,
        };
        use std::io::Write;
        let body = b"defghijklmnopqrstuvwxyz";
        let path = std::env::temp_dir().join(format!(
            "conest-attachment-output-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        std::fs::File::create_new(&path)
            .unwrap()
            .write_all(body)
            .unwrap();
        let name = path.to_str().unwrap();
        // SAFETY: name points to the exact encoded path during registration.
        let source = unsafe {
            conest_attachment_source_reserve_v2(
                name.as_ptr(),
                name.len(),
                body.len() as u64,
                128 * 1024,
            )
        };
        assert_ne!(source, 0);
        let aad = br#"{"version":2,"index":0}"#;
        let mut header = vec![3; KEY_NONCE];
        header[KEY_NONCE - 8..].fill(0);
        header.extend_from_slice(aad);
        let mut expected = header[..KEY_NONCE].to_vec();
        expected.resize(PREFIX, 0);
        expected.extend_from_slice(aad);
        expected.extend_from_slice(body);
        expected.extend([0; AEAD_TAG_LEN]);
        super::super::transform(&mut expected, aad.len(), SEAL, 0, 0).unwrap();
        let id = conest_sealed_output_reserve_v1(body.len());
        assert_ne!(id, 0);
        // SAFETY: the complete header is initialized and alive for the call.
        let sealed =
            unsafe { conest_sealed_output_apply_v1(id, source, 0, header.as_ptr(), header.len()) };
        conest_attachment_source_release_v2(std::ptr::without_provenance_mut(source));
        std::fs::remove_file(path).unwrap();
        assert!(sealed);
        let mut hash = [0; HASH];
        // SAFETY: the digest is writable and the output is alive until release.
        let output = unsafe { conest_sealed_output_take_v1(id, body.len(), hash.as_mut_ptr()) };
        assert!(!output.is_null());
        assert_eq!(hash.as_slice(), &expected[KEY_NONCE..KEY_NONCE + HASH]);
        // SAFETY: an exact-length claim includes one authentication tag.
        let bytes = unsafe { std::slice::from_raw_parts(output, body.len() + AEAD_TAG_LEN) };
        assert_eq!(bytes, &expected[PREFIX + aad.len()..]);
        conest_sealed_output_release_v1(std::ptr::without_provenance_mut(id));
        assert!(!POOL.lock().unwrap().slots.contains_key(&id));
    }

    #[test]
    fn reservations_and_unreachable_results_are_bounded() {
        let mut pool = Pool::default();
        for length in [0, ATTACHMENT_LAN_BLOCK_SIZE as usize + 1, usize::MAX] {
            assert!(pool.reserve(length).is_none());
        }
        for _ in 0..MAX_SLOTS {
            assert!(pool.reserve(1).is_some());
        }
        assert!(pool.reserve(1).is_none());
        for id in 1..=MAX_SLOTS {
            pool.release(id);
        }
        assert_eq!(pool.bytes, 0);
        let big = ATTACHMENT_LAN_BLOCK_SIZE as usize;
        for _ in 0..MAX_BYTES / (big + MAX_OVERHEAD) {
            assert!(pool.reserve(big).is_some());
        }
        assert!(pool.reserve(big).is_none());
        assert!(pool.bytes <= MAX_BYTES);
    }

    #[test]
    fn cancelled_work_stays_charged_until_completion() {
        let mut pool = Pool::default();
        let id = pool.reserve(9).unwrap();
        assert_eq!(pool.begin(id), Some(9));
        assert!(pool.begin(id).is_none());
        pool.release(id);
        pool.release(id);
        assert!(pool.bytes > 0);
        assert!(!pool.finish(id, Some(frame(9))));
        assert_eq!(pool.bytes, 0);
        assert!(pool.take(id, 9).is_none());
        let next = pool.reserve(9).unwrap();
        assert_ne!(id, next);
        assert!(pool.begin(next).is_some());
        assert!(!pool.finish(next, None));
        assert_eq!(pool.bytes, 0);
    }

    #[test]
    fn stale_or_duplicate_claims_cannot_reopen_output() {
        let mut pool = Pool::default();
        let id = pool.reserve(23).unwrap();
        assert!(pool.take(id, 23).is_none());
        assert_eq!(pool.begin(id), Some(23));
        assert!(pool.take(id, 23).is_none());
        assert!(pool.finish(id, Some(frame(23))));
        assert!(pool.take(id, 24).is_none());
        let (bytes, hash) = pool.take(id, 23).unwrap();
        assert_eq!(hash, [7; HASH]);
        assert!(pool.take(id, 23).is_none());
        for _ in 1..MAX_SLOTS {
            pool.reserve(1).unwrap();
        }
        // SAFETY: the ticket is still live even after the map grew.
        assert_eq!(unsafe { *bytes.add(38) }, 7);
        pool.release(id);
        let used = pool.bytes;
        pool.release(id);
        assert_eq!(pool.bytes, used);
        assert!(pool.take(id, 23).is_none());
    }

    #[test]
    fn failure_or_an_abandoned_reply_releases_without_collection() {
        let mut pool = Pool::default();
        let id = pool.reserve(13).unwrap();
        assert!(pool.begin(id).is_some());
        assert!(pool.finish(id, Some(frame(13))));
        pool.release(id);
        assert!(pool.take(id, 13).is_none());
        assert_eq!(pool.bytes, 0);
        let id = conest_sealed_output_reserve_v1(11);
        assert_ne!(id, 0);
        // SAFETY: a null header must be rejected before any input access.
        assert!(!unsafe { conest_sealed_output_apply_v1(id, 0, 0, std::ptr::null(), usize::MAX) });
        assert!(!POOL.lock().unwrap().slots.contains_key(&id));
    }
}
