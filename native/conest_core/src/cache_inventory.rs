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
