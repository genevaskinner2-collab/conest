//! One Matrix SDK database location per installed login. The parent
//! directory can also hold a legacy database or another saved account.
use std::{
    fs, io,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, ensure};
use matrix_sdk::ruma::TransactionId;
use serde_json::Value;

pub(super) struct AccountStore {
    root: PathBuf,
    name: String,
}

fn require_directory(path: &Path) -> Result<()> {
    ensure!(
        fs::symlink_metadata(path)?.file_type().is_dir(),
        "Expected a local Matrix directory"
    );
    Ok(())
}

impl AccountStore {
    pub fn fresh(root: &Path) -> Result<Self> {
        fs::create_dir_all(root)?;
        require_directory(root)?;
        let name = format!("s{}", TransactionId::new());
        let store = Self {
            root: root.to_owned(),
            name,
        };
        ensure!(store.generated(), "Unexpected Matrix store ID");
        // Never adopt an existing name after a collision.
        fs::create_dir(store.path())?;
        Ok(store)
    }

    pub fn restore(root: &Path, field: Option<&Value>) -> Result<Self> {
        let name = match field {
            None | Some(Value::Null) => "",
            Some(value) => value.as_str().context("Expected a Matrix store name")?,
        };
        ensure!(
            name.len() <= 255
                && name
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_')),
            "Invalid Matrix store name"
        );
        fs::create_dir_all(root)?;
        require_directory(root)?;
        let store = Self {
            root: root.to_owned(),
            name: name.to_owned(),
        };
        if !name.is_empty() {
            let path = store.path();
            match fs::create_dir(&path) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                    require_directory(&path)?
                }
                Err(error) => return Err(error.into()),
            }
        }
        Ok(store)
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn path(&self) -> PathBuf {
        self.root.join(&self.name)
    }

    pub(super) fn generated(&self) -> bool {
        self.name.strip_prefix('s').is_some_and(|id| {
            id.len() == 32
                && id
                    .bytes()
                    .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
        })
    }

    /// The caller can confirm the profile, never supply a replacement
    /// path. Only an owned, generated login directory can be removed.
    pub fn remove(&self, root: &Path) -> Result<()> {
        ensure!(root == self.root, "Matrix profile changed");
        ensure!(self.generated(), "Keep the legacy Matrix store");
        require_directory(&self.root)?;
        let path = self.path();
        require_directory(&path)?;
        fs::remove_dir_all(path)?;
        Ok(())
    }

    pub fn abandon(&self) {
        let _ = self.remove(&self.root);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    struct Scratch(PathBuf);

    impl Scratch {
        fn new() -> Self {
            let dir = std::env::temp_dir().join(format!("matrix-stores-{}", TransactionId::new()));
            fs::create_dir(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn new_logins_and_aborted_sign_ins_keep_prior_stores_until_selected_logout() {
        let Scratch(ref root) = Scratch::new();
        let Scratch(ref other) = Scratch::new();
        let legacy = root.join("legacy.db");
        fs::write(&legacy, b"legacy").unwrap();
        let first = AccountStore::fresh(root).unwrap();
        let marker = first.path().join("draft");
        fs::write(&marker, b"draft").unwrap();
        let pending = AccountStore::fresh(root).unwrap();
        pending.abandon();
        assert!(!pending.path().exists());
        let second = AccountStore::fresh(root).unwrap();
        assert_eq!(fs::read(&marker).unwrap(), b"draft");
        assert!(first.remove(other).is_err());
        assert_eq!(fs::read(&marker).unwrap(), b"draft");
        let restored = AccountStore::restore(root, Some(&json!(first.name()))).unwrap();
        restored.remove(root).unwrap();
        assert!(!marker.exists());
        assert!(second.path().is_dir());
        assert_eq!(fs::read(&legacy).unwrap(), b"legacy");
    }

    #[test]
    fn legacy_roots_and_unrecognized_store_names_are_never_swept() {
        let Scratch(ref root) = Scratch::new();
        for field in [
            None,
            Some(json!("")),
            Some(Value::Null),
            Some(json!("older_store-1")),
        ] {
            let store = AccountStore::restore(root, field.as_ref()).unwrap();
            assert!(store.remove(root).is_err());
            assert!(store.path().is_dir());
        }
        for field in [
            json!("."),
            json!(".."),
            json!("a/b"),
            json!(r"a\b"),
            json!("/"),
            json!(false),
        ] {
            assert!(AccountStore::restore(root, Some(&field)).is_err());
        }
    }

    #[cfg(unix)]
    #[test]
    fn redirected_store_and_profile_are_left_untouched() {
        use std::os::unix::fs::symlink;
        let Scratch(ref root) = Scratch::new();
        let Scratch(ref other) = Scratch::new();
        let first = AccountStore::fresh(root).unwrap();
        fs::remove_dir(first.path()).unwrap();
        symlink(other, first.path()).unwrap();
        assert!(AccountStore::restore(root, Some(&json!(first.name()))).is_err());
        assert!(first.remove(root).is_err());
        assert!(AccountStore::fresh(&first.path()).is_err());
        assert!(other.is_dir());
        assert!(first.path().is_symlink());
    }
}
