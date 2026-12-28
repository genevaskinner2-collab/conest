//! Deployed v2 keeps the Dart-produced JSON AAD byte for byte. CAT2's
//! manifest digest is a different format. Only ciphertext + tag and the
//! separate plaintext SHA-256 go on the wire.

mod output;

use chacha20poly1305::{
    Tag, XChaCha20Poly1305, XNonce,
    aead::{AeadInPlace, KeyInit},
};
use sha2::{Digest, Sha256};

use super::{AEAD_TAG_LEN, ATTACHMENT_LAN_BLOCK_SIZE, source};

const KEY: usize = 32;
const NONCE: usize = 24;
const HASH: usize = 32;
const PREFIX: usize = KEY + NONCE + 2 * HASH;
const MAX_AAD: usize = 4096;
const OPEN: u32 = 0;
const SEAL: u32 = 1;
const OPEN_RELAY: u32 = 2;

/// One contiguous, caller-owned allocation. The plaintext hash is output
/// when sealing and required input when opening. A relay additionally
/// authenticates the content address of the sealed blob before decryption.
///
/// # Safety
/// `frame` must reference `len` initialized, exclusively writable bytes:
/// key[32], nonce[24], plaintext hash[32], blob hash[32], AAD, block, tag[16].
/// A private-spool read fills the block itself. No references are retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_attachment_block_apply_v2(
    frame: *mut u8,
    len: usize,
    aad_len: usize,
    mode: u32,
    source_id: usize,
    index: u32,
) -> bool {
    if frame.is_null()
        || !(1..=MAX_AAD).contains(&aad_len)
        || !matches!(mode, OPEN | SEAL | OPEN_RELAY)
        || (source_id != 0 && mode != SEAL)
    {
        return false;
    }
    let overhead = PREFIX + aad_len + AEAD_TAG_LEN;
    if !(overhead + 1..=overhead + ATTACHMENT_LAN_BLOCK_SIZE as usize).contains(&len) {
        return false;
    }
    // SAFETY: the caller supplies the initialized allocation for this call.
    let frame = unsafe { std::slice::from_raw_parts_mut(frame, len) };
    if transform(frame, aad_len, mode, source_id, index).is_none() {
        frame.fill(0);
        return false;
    }
    true
}

fn transform(
    frame: &mut [u8],
    aad_len: usize,
    mode: u32,
    source_id: usize,
    index: u32,
) -> Option<()> {
    let (key, rest) = frame.split_at_mut(KEY);
    let (nonce, rest) = rest.split_at_mut(NONCE);
    let (hash, rest) = rest.split_at_mut(HASH);
    let (blob_hash, rest) = rest.split_at_mut(HASH);
    let (aad, sealed) = rest.split_at_mut(aad_len);
    if mode == OPEN_RELAY && Sha256::digest(&*sealed).as_slice() != blob_hash {
        return None;
    }
    let (payload, tag) = sealed.split_at_mut(sealed.len() - AEAD_TAG_LEN);
    if source_id != 0
        && (nonce[16..] != (index as u64).to_be_bytes() || !source::read(source_id, index, payload))
    {
        return None;
    }
    let cipher = XChaCha20Poly1305::new_from_slice(key).ok()?;
    let nonce = XNonce::from_slice(nonce);
    if mode == SEAL {
        hash.copy_from_slice(&Sha256::digest(&*payload));
        let mac = cipher.encrypt_in_place_detached(nonce, aad, payload).ok()?;
        tag.copy_from_slice(&mac);
    } else {
        cipher
            .decrypt_in_place_detached(nonce, aad, payload, Tag::from_slice(tag))
            .ok()?;
        if Sha256::digest(&*payload).as_slice() != hash {
            return None;
        }
    }
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};

    // Captured from Dart jsonEncode + cryptography for the last 23 bytes of
    // a 262167-byte file (byte i % 251). The ID includes UTF-8 and escapes.
    const AAD: &str = r#"{"version":2,"attachmentId":"att-猫-\"📎\"\\","fileHashBase64":"if0c8BTFkljvM5LyGmI4SlENpnYZx1HmjrU82J2XlcE=","sizeBytes":262167,"blockSize":131072,"index":2,"plaintextLength":23}"#;
    const PLAIN: &[u8] = b"defghijklmnopqrstuvwxyz";
    const SEALED: &str = "xvBrcl0CfArsEq6ZRQAJmEe0Ra3nM5tge6aUbzxCVpflqIXbbY/7";
    const DIGEST: &str = "cTR15Abe7IdVS3+f9bdc88g0tJY3EzsUPdZulQZxzsg=";

    fn example() -> Vec<u8> {
        let mut frame = BASE64
            .decode("AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=")
            .unwrap();
        frame.extend(BASE64.decode("KissLS4vMDEyMzQ1Njc4OQAAAAAAAAAC").unwrap());
        frame.extend(BASE64.decode(DIGEST).unwrap());
        let sealed = BASE64.decode(SEALED).unwrap();
        frame.extend(Sha256::digest(&sealed));
        frame.extend(AAD.as_bytes());
        frame.extend(sealed);
        frame
    }

    fn apply(frame: &mut [u8], mode: u32) -> bool {
        unsafe {
            conest_attachment_block_apply_v2(frame.as_mut_ptr(), frame.len(), AAD.len(), mode, 0, 0)
        }
    }

    #[test]
    fn dart_json_aad_and_exact_tail_bytes_work_in_both_directions() {
        let mut frame = example();
        let start = PREFIX + AAD.len();
        assert!(apply(&mut frame, OPEN_RELAY));
        assert_eq!(&frame[start..start + PLAIN.len()], PLAIN);
        frame[KEY + NONCE..KEY + NONCE + HASH].fill(0);
        frame[start + PLAIN.len()..].fill(0);
        assert!(apply(&mut frame, SEAL));
        assert_eq!(frame, example());
        assert!(apply(&mut frame, OPEN));
        assert_eq!(&frame[start..start + PLAIN.len()], PLAIN);
    }

    #[test]
    fn rejects_tampering_and_wipes_every_unverified_result() {
        for (position, mode) in [
            (KEY, OPEN),
            (KEY + NONCE, OPEN),
            (PREFIX - 1, OPEN_RELAY),
            (PREFIX, OPEN),
            (PREFIX + AAD.len(), OPEN),
            (example().len() - 1, OPEN),
        ] {
            let mut frame = example();
            frame[position] ^= 1;
            assert!(!apply(&mut frame, mode));
            assert!(frame.iter().all(|byte| *byte == 0));
        }
    }

    #[test]
    fn rejects_invalid_layout_before_accessing_caller_memory() {
        let mut frame = example();
        let p = frame.as_mut_ptr();
        let len = frame.len();
        unsafe {
            assert!(!conest_attachment_block_apply_v2(
                std::ptr::null_mut(),
                len,
                AAD.len(),
                SEAL,
                0,
                0
            ));
            assert!(!conest_attachment_block_apply_v2(
                p,
                len,
                usize::MAX,
                SEAL,
                0,
                0
            ));
            assert!(!conest_attachment_block_apply_v2(p, len, 0, SEAL, 0, 0));
            assert!(!conest_attachment_block_apply_v2(
                p,
                PREFIX + AAD.len() + AEAD_TAG_LEN,
                AAD.len(),
                OPEN,
                0,
                0
            ));
            assert!(!conest_attachment_block_apply_v2(
                p,
                len,
                AAD.len(),
                OPEN,
                1,
                0
            ));
            assert!(!conest_attachment_block_apply_v2(
                p,
                len,
                AAD.len(),
                3,
                0,
                0
            ));
        }
        assert_eq!(frame, example());
    }
}
