//! Exact V1 encrypted JSON envelope used by VaultStore. The caller supplies
//! the existing key and fresh nonce. Only the authenticated plaintext is
//! passed to the snapshot parser. No file handles or state are retained.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use chacha20poly1305::{
    ChaCha20Poly1305, Nonce, Tag,
    aead::{AeadInPlace, KeyInit},
};
use serde::Deserialize;

const AAD: &[u8] = b"conest.vault.v1";
const HEADER: usize = 32 + 12;
const MAX_CLEAR: usize = 64 * 1024 * 1024;
const MAX_FILE: usize = MAX_CLEAR.div_ceil(3) * 4 + 128;
const INVALID: i64 = -1;
const COMPAT: i64 = -2;
const AUTH_FAILED: i64 = -3;

const PREFIX: &[u8] = br#"{"version":1,"nonceBase64":""#;
const BODY: &[u8] = br#"","ciphertextBase64":""#;
const MAC: &[u8] = br#"","macBase64":""#;
const END: &[u8] = br#""}"#;
const FIXED: usize = PREFIX.len() + 16 + BODY.len() + MAC.len() + 24 + END.len();

fn seal(cipher: &ChaCha20Poly1305, nonce: &[u8], data: &mut [u8], out: &mut [u8]) -> i64 {
    let count = FIXED + data.len().div_ceil(3) * 4;
    if count > out.len() {
        return INVALID;
    }
    let Ok(tag) = cipher.encrypt_in_place_detached(Nonce::from_slice(nonce), AAD, data) else {
        return INVALID;
    };
    let mut pos = 0;
    for (field, bytes) in [(PREFIX, nonce), (BODY, &*data), (MAC, tag.as_slice())] {
        out[pos..pos + field.len()].copy_from_slice(field);
        pos += field.len();
        let Ok(written) = STANDARD.encode_slice(bytes, &mut out[pos..]) else {
            return INVALID;
        };
        pos += written;
    }
    out[pos..count].copy_from_slice(END);
    count as i64
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Envelope<'a> {
    version: u8,
    nonce_base64: &'a str,
    ciphertext_base64: &'a str,
    mac_base64: &'a str,
}

fn open(cipher: &ChaCha20Poly1305, data: &[u8], out: &mut [u8]) -> i64 {
    // All spelling/format differences go to the deployed reader *before*
    // attempting authentication. A tag failure is always terminal here.
    let Ok(fields) = serde_json::from_slice::<Envelope>(data) else {
        return COMPAT;
    };
    let mut nonce = [0; 12];
    let mut tag = [0; 16];
    if fields.version != 1
        || STANDARD.decode_slice(fields.nonce_base64, &mut nonce) != Ok(12)
        || STANDARD.decode_slice(fields.mac_base64, &mut tag) != Ok(16)
    {
        return COMPAT;
    }
    let Ok(n) = STANDARD.decode_slice(fields.ciphertext_base64, out) else {
        return COMPAT;
    };
    if cipher
        .decrypt_in_place_detached(
            Nonce::from_slice(&nonce),
            AAD,
            &mut out[..n],
            Tag::from_slice(&tag),
        )
        .is_err()
    {
        out[..n].fill(0);
        return AUTH_FAILED;
    }
    n as i64
}

/// Operation 0 probes the ABI without buffers. For 1 (seal) and 2 (open),
/// input is [key (32), nonce (12, ignored on open), payload]. Returns the
/// output length, or a negative status. Buffer ownership stays with Dart.
///
/// # Safety
/// Both regions must be live, initialized, exclusively held allocations of
/// the specified lengths for the call. The caller erases the scratch buffers
/// after copying out the result. No pointer is retained across the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_vault_envelope_v1(
    op: u32,
    input: *mut u8,
    len: usize,
    output: *mut u8,
    capacity: usize,
) -> i64 {
    if op == 0 {
        return 1;
    }
    let (max_in, max_out) = match op {
        1 => (MAX_CLEAR, MAX_FILE),
        2 => (MAX_FILE, MAX_CLEAR),
        _ => return INVALID,
    };
    if !(HEADER..=HEADER + max_in).contains(&len)
        || capacity > max_out
        || input.is_null()
        || output.is_null()
        || input.addr().checked_add(len).is_none()
        || output.addr().checked_add(capacity).is_none()
        || (input.addr() < output.addr() + capacity && output.addr() < input.addr() + len)
    {
        return INVALID;
    }
    // SAFETY: bounded disjoint caller-owned buffers, borrowed synchronously.
    let source = unsafe { std::slice::from_raw_parts_mut(input, len) };
    let target = unsafe { std::slice::from_raw_parts_mut(output, capacity) };
    let (head, data) = source.split_at_mut(HEADER);
    let (key, nonce) = head.split_at(32);
    let Ok(cipher) = ChaCha20Poly1305::new_from_slice(key) else {
        return INVALID;
    };
    if op == 1 {
        seal(&cipher, nonce, data, target)
    } else {
        open(&cipher, data, target)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr::null_mut;

    fn run(op: u32, src: &mut [u8], dst: &mut [u8]) -> i64 {
        // SAFETY: exclusive slices disjoint by construction.
        unsafe {
            conest_vault_envelope_v1(op, src.as_mut_ptr(), src.len(), dst.as_mut_ptr(), dst.len())
        }
    }

    #[test]
    fn exact_json_authentication_and_padding() {
        for n in [0, 1, 2, 3, 257, 65539] {
            let mut input = vec![n as u8; HEADER + n];
            let mut out = vec![0; FIXED + n.div_ceil(3) * 4];
            assert_eq!(run(1, &mut input, &mut out), out.len() as i64);
            let mut opened = vec![n as u8; HEADER];
            opened.extend_from_slice(&out);
            let mut clear = vec![0; n];
            assert_eq!(run(2, &mut opened, &mut clear), n as i64);
            assert_eq!(clear, vec![n as u8; n]);
            opened[0] ^= 1;
            assert_eq!(run(2, &mut opened, &mut clear), AUTH_FAILED);
            assert_eq!(clear, vec![0; n]);
            opened.pop();
            assert_eq!(run(2, &mut opened, &mut clear), COMPAT);
        }
    }

    #[test]
    fn abi_rejects_bad_operation_aliases_and_lengths() {
        let mut input = [0; HEADER + 1];
        let mut target = [0; FIXED + 3];
        assert_eq!(run(1, &mut input, &mut target), INVALID);
        assert_eq!(run(2, &mut input[..HEADER - 1], &mut target), INVALID);
        assert_eq!(run(3, &mut input, &mut target), INVALID);
        let p = input.as_mut_ptr();
        // SAFETY: probe and invalid requests reject before dereferencing.
        unsafe {
            assert_eq!(conest_vault_envelope_v1(0, null_mut(), 0, null_mut(), 0), 1);
            assert_eq!(conest_vault_envelope_v1(1, p, HEADER, p.add(1), 4), INVALID);
            assert_eq!(
                conest_vault_envelope_v1(2, p, usize::MAX, target.as_mut_ptr(), 3),
                INVALID
            );
            assert_eq!(
                conest_vault_envelope_v1(2, p, HEADER, null_mut(), 0),
                INVALID
            );
        }
    }
}
