//! The SDK requires one complete attachment buffer. Check the homeserver's
//! existing upload limit before allocating and never read past a changed file.
use anyhow::{Context, Result, ensure};
use std::io::Read;
use std::path::Path;

pub(super) fn read(path: &Path, limit: u64) -> Result<Vec<u8>> {
    // Refuse special files before opening them (e.g. a pipe can block).
    ensure!(
        path.metadata()?.is_file(),
        "Matrix upload requires a regular file"
    );
    let mut file = std::fs::File::open(path)?;
    let before = file.metadata()?;
    ensure!(before.is_file(), "Matrix upload requires a regular file");
    let bytes = bounded(&mut file, before.len(), limit)?;
    let after = file.metadata()?;
    ensure!(
        before.len() == after.len() && before.modified().ok() == after.modified().ok(),
        "Matrix upload changed while reading"
    );
    Ok(bytes)
}

fn bounded(source: &mut impl Read, length: u64, limit: u64) -> Result<Vec<u8>> {
    ensure!(length <= limit, "M_CONEST_UPLOAD_LIMIT {limit}");
    let size = usize::try_from(length).context("Matrix attachment is too large")?;
    let mut data = Vec::new();
    data.try_reserve_exact(size)
        .context("Matrix attachment is too large")?;
    source.take(length).read_to_end(&mut data)?;
    ensure!(
        data.len() == size && source.read(&mut [0])? == 0,
        "Matrix upload changed while reading"
    );
    Ok(data)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn oversize_is_refused_before_any_read_or_allocation() {
        let mut file = Cursor::new(b"private");
        let err = bounded(&mut file, u64::MAX, 10).unwrap_err();
        assert_eq!(err.to_string(), "M_CONEST_UPLOAD_LIMIT 10");
        assert_eq!(file.position(), 0);
        assert!(read(Path::new("."), u64::MAX).is_err());
    }

    #[test]
    fn growth_or_truncation_cannot_produce_a_partial_upload() {
        let mut grown = Cursor::new(b"abcdef");
        assert!(bounded(&mut grown, 2, 3).is_err());
        assert_eq!(grown.position(), 3);
        assert!(bounded(&mut Cursor::new(b"a"), 3, 3).is_err());
        assert_eq!(bounded(&mut Cursor::new(b"abc"), 3, 3).unwrap(), b"abc");
    }
}
