use std::collections::HashSet;
use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;
use std::time::Duration;

#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, PermissionsExt};
#[cfg(windows)]
use std::os::windows::fs::OpenOptionsExt;

const RETRY_DELAY: Duration = Duration::from_millis(500);
const MAX_ATTEMPTS: usize = 120;

// Older clients can start the downloaded helper while still saving.
const LOCK_POLL_DELAY: Duration = Duration::from_millis(250);
const LOCK_POLL_MAX_ATTEMPTS: usize = 40; // 10 s ceiling

fn main() {
    if let Err(error) = run() {
        eprintln!("conest_updater: {error}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let config = Config::from_args()?;
    apply_update(&config, LOCK_POLL_MAX_ATTEMPTS)?;
    // apply_update has closed its lock handle, so the new app can acquire it.
    launch_application(&config)
}

fn apply_update(config: &Config, lock_attempts: usize) -> Result<(), String> {
    if !config.staging_dir.is_dir() {
        return Err(format!(
            "staging directory does not exist: {}",
            config.staging_dir.display()
        ));
    }
    // Keep ownership across the entire copy including Windows sharing retries.
    // Clients predating --data-root can still have a portable profile.
    let portable = config.bundle_dir.join("conest_data");
    let data_root = config
        .data_root
        .as_deref()
        .or_else(|| portable.is_dir().then_some(portable.as_path()));
    let _profile = data_root
        .map(|root| lock_profile(root, lock_attempts))
        .transpose()?;
    fs::create_dir_all(&config.bundle_dir)
        .map_err(|error| format!("could not prepare bundle directory: {error}"))?;

    let mut last_error = None;
    for _ in 0..MAX_ATTEMPTS {
        match sync_directories(&config.staging_dir, &config.bundle_dir) {
            Ok(()) => return Ok(()),
            Err(error) => {
                last_error = Some(error);
                thread::sleep(RETRY_DELAY);
            }
        }
    }

    Err(format!(
        "could not apply update after {MAX_ATTEMPTS} attempts: {}",
        last_error.unwrap_or_else(|| "unknown error".to_owned())
    ))
}

/// A leftover file is harmless once the OS releases its lock. Never unlink
/// it: on Unix another process could then lock a different inode at this path.
fn lock_profile(root: &Path, max_attempts: usize) -> Result<fs::File, String> {
    fs::create_dir_all(root).map_err(|error| format!("could not open profile: {error}"))?;
    let path = root.join("conest.lock");
    for attempt in 0..max_attempts {
        match try_lock_profile(&path) {
            Ok(file) => return Ok(file),
            Err(error) if attempt + 1 == max_attempts => {
                return Err(format!("could not lock profile for update: {error}"));
            }
            Err(_) => thread::sleep(LOCK_POLL_DELAY),
        }
    }
    Err("no profile lock attempts allowed".to_owned())
}

fn try_lock_profile(path: &Path) -> io::Result<fs::File> {
    let mut options = fs::OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    // Allow readers and writers to contend for the byte-range lock, but
    // prevent an older Windows client from deleting it during teardown.
    #[cfg(windows)]
    options.share_mode(0x1 | 0x2); // FILE_SHARE_READ | FILE_SHARE_WRITE
    let file = options.open(path)?;
    #[cfg(unix)]
    {
        use std::ffi::{c_int, c_long};
        use std::os::fd::AsRawFd;

        // Dart's RandomAccessFile.lock uses POSIX record locks. Rust's
        // File::try_lock uses flock here, which does not contend with them.
        unsafe extern "C" {
            fn lockf(fd: c_int, cmd: c_int, len: c_long) -> c_int;
        }
        const F_TLOCK: c_int = 2;
        // SAFETY: the live read/write descriptor starts at offset zero.
        // A length of zero locks the full file including future growth.
        if unsafe { lockf(file.as_raw_fd(), F_TLOCK, 0) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // An older client may have unlinked the file between open and lock.
        let held = file.metadata()?;
        let named = fs::symlink_metadata(path)?;
        if (held.dev(), held.ino()) != (named.dev(), named.ino()) {
            return Err(io::ErrorKind::WouldBlock.into());
        }
    }
    #[cfg(not(unix))]
    file.try_lock()?;
    Ok(file)
}

struct Config {
    staging_dir: PathBuf,
    bundle_dir: PathBuf,
    app_binary: String,
    data_root: Option<PathBuf>,
}

impl Config {
    fn from_args() -> Result<Self, String> {
        let mut staging_dir = None;
        let mut bundle_dir = None;
        let mut app_binary = None;
        let mut data_root = None;
        let mut args = env::args().skip(1).peekable();
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "--staging-dir" => staging_dir = Some(next_arg(&mut args, &arg)?),
                "--bundle-dir" => bundle_dir = Some(next_arg(&mut args, &arg)?),
                "--app-binary" => app_binary = Some(next_arg(&mut args, &arg)?),
                "--data-root" => data_root = Some(next_arg(&mut args, &arg)?),
                "--help" | "-h" => return Err(usage()),
                value => return Err(format!("unknown option: {value}\n\n{}", usage())),
            }
        }
        Ok(Self {
            staging_dir: PathBuf::from(
                staging_dir.ok_or_else(|| format!("missing --staging-dir\n\n{}", usage()))?,
            ),
            bundle_dir: PathBuf::from(
                bundle_dir.ok_or_else(|| format!("missing --bundle-dir\n\n{}", usage()))?,
            ),
            app_binary: app_binary.ok_or_else(|| format!("missing --app-binary\n\n{}", usage()))?,
            data_root: data_root.map(PathBuf::from),
        })
    }
}

fn usage() -> String {
    "usage: conest_updater --staging-dir <dir> --bundle-dir <dir> --app-binary <name> \
     [--data-root <dir>]"
        .to_owned()
}

fn next_arg(
    args: &mut std::iter::Peekable<impl Iterator<Item = String>>,
    option: &str,
) -> Result<String, String> {
    args.next()
        .ok_or_else(|| format!("missing value for {option}\n\n{}", usage()))
}

fn sync_directories(source: &Path, destination: &Path) -> Result<(), String> {
    // A portable installation keeps its vault, keys and even the running
    // update's staging area under conest_data beside the executable.
    // Check the whole top level before changing any installed file.
    let entries = read_directory(source)?;
    if entries.iter().any(|entry| {
        entry
            .file_name()
            .to_string_lossy()
            .trim_end_matches(['.', ' '])
            .eq_ignore_ascii_case("conest_data")
    }) {
        return Err("The update includes a reserved profile directory.".to_owned());
    }
    copy_entries(entries, destination, true)?;
    // Only the app's resource trees are mirrors of the incoming package.
    // Other top-level entries may belong to the user or a portable profile.
    for name in ["data", "lib"] {
        let staged = source.join(name);
        if staged.is_dir() {
            remove_stale_entries(&staged, &destination.join(name))?;
        }
    }
    Ok(())
}

fn copy_entries(entries: Vec<fs::DirEntry>, destination: &Path, root: bool) -> Result<(), String> {
    for entry in entries {
        let source_path = entry.path();
        let destination_path = destination.join(entry.file_name());
        let file_type = entry
            .file_type()
            .map_err(|error| format!("could not inspect {}: {error}", source_path.display()))?;
        if file_type.is_symlink() || destination_path.is_symlink() {
            return Err("Cannot install over a linked bundle entry.".to_owned());
        }
        if file_type.is_dir() {
            if destination_path.is_file() {
                fs::remove_file(&destination_path).map_err(|error| {
                    format!(
                        "could not remove file {} before creating directory: {error}",
                        destination_path.display()
                    )
                })?;
            }
            fs::create_dir_all(&destination_path).map_err(|error| {
                format!(
                    "could not create directory {}: {error}",
                    destination_path.display()
                )
            })?;
            copy_entries(read_directory(&source_path)?, &destination_path, false)?;
        } else if file_type.is_file() {
            let bridge = root && entry.file_name() == "lyrebird";
            copy_file(&source_path, &destination_path, bridge)?;
        }
    }
    Ok(())
}

fn copy_file(source: &Path, destination: &Path, bridge: bool) -> Result<(), String> {
    if let Some(parent) = destination.parent() {
        fs::create_dir_all(parent).map_err(|error| {
            format!(
                "could not create parent directory {}: {error}",
                parent.display()
            )
        })?;
    }
    let temp_destination = destination.with_file_name(format!(
        ".{}.updating",
        destination
            .file_name()
            .map(|value| value.to_string_lossy().to_string())
            .unwrap_or_else(|| "conest".to_owned())
    ));
    if let Err(error) = fs::remove_file(&temp_destination)
        && error.kind() != io::ErrorKind::NotFound
    {
        return Err(format!("could not clear interrupted update file: {error}"));
    }
    fs::copy(source, &temp_destination).map_err(|error| {
        format!(
            "could not copy {} to {}: {error}",
            source.display(),
            temp_destination.display()
        )
    })?;
    preserve_permissions(source, &temp_destination, bridge)?;
    // A rename replaces a regular file atomically. Unlinking first would
    // lose the previous executable on interruption or a Windows sharing error.
    if destination.is_dir() {
        remove_path(destination)?;
    }
    fs::rename(&temp_destination, destination).map_err(|error| {
        format!(
            "could not move {} into place at {}: {error}",
            temp_destination.display(),
            destination.display()
        )
    })?;
    Ok(())
}

fn remove_stale_entries(source: &Path, destination: &Path) -> Result<(), String> {
    let source_entries = read_directory(source)?;
    let source_names = source_entries
        .iter()
        .map(|entry| entry.file_name())
        .collect::<HashSet<_>>();
    for entry in read_directory(destination)? {
        let destination_path = entry.path();
        let file_name = entry.file_name();
        if !source_names.contains(&file_name) {
            remove_path(&destination_path)?;
            continue;
        }
        let source_path = source.join(&file_name);
        let destination_type = entry.file_type().map_err(|error| {
            format!(
                "could not inspect destination {}: {error}",
                destination_path.display()
            )
        })?;
        let source_type = fs::metadata(&source_path)
            .map_err(|error| {
                format!(
                    "could not inspect source {}: {error}",
                    source_path.display()
                )
            })?
            .file_type();
        if source_type.is_dir() && destination_type.is_dir() {
            remove_stale_entries(&source_path, &destination_path)?;
        }
    }
    Ok(())
}

fn remove_path(path: &Path) -> Result<(), String> {
    if path.is_dir() {
        fs::remove_dir_all(path)
            .map_err(|error| format!("could not remove directory {}: {error}", path.display()))
    } else {
        fs::remove_file(path)
            .map_err(|error| format!("could not remove file {}: {error}", path.display()))
    }
}

fn read_directory(path: &Path) -> Result<Vec<fs::DirEntry>, String> {
    let mut entries = fs::read_dir(path)
        .map_err(|error| format!("could not read {}: {error}", path.display()))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| format!("could not enumerate {}: {error}", path.display()))?;
    entries.sort_by_key(|entry| entry.file_name());
    Ok(entries)
}

fn launch_application(config: &Config) -> Result<(), String> {
    let app_path = config.bundle_dir.join(&config.app_binary);
    Command::new(&app_path)
        .current_dir(&config.bundle_dir)
        .spawn()
        .map_err(|error| format!("could not relaunch {}: {error}", app_path.display()))?;
    Ok(())
}

#[cfg(unix)]
fn preserve_permissions(source: &Path, destination: &Path, bridge: bool) -> Result<(), String> {
    let mode = fs::metadata(source)
        .map_err(|error| {
            format!(
                "could not inspect permissions for {}: {error}",
                source.display()
            )
        })?
        .permissions()
        .mode();
    // Prior clients extract the bridge as a plain file. The downloaded
    // helper is the first code able to restore its owner execute bit.
    let mode = if cfg!(target_os = "linux") && bridge {
        mode | 0o100
    } else {
        mode
    };
    let permissions = fs::Permissions::from_mode(mode);
    fs::set_permissions(destination, permissions).map_err(|error| {
        format!(
            "could not preserve permissions from {} to {}: {error}",
            source.display(),
            destination.display()
        )
    })?;
    Ok(())
}

#[cfg(not(unix))]
fn preserve_permissions(_source: &Path, _destination: &Path, _bridge: bool) -> Result<(), String> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Fixture(PathBuf);

    impl Fixture {
        fn new() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let dir = env::temp_dir().join(format!(
                "conest-upgrade-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn live_profile_blocks_changes_but_stale_lock_allows_upgrade() {
        use std::io::{BufRead, BufReader, Write};
        use std::process::Stdio;

        // POSIX record locks belong to the process. A second handle in
        // this process would be allowed to acquire the very same lock.
        const OWNER: &str = "CONEST_TEST_HOLD_UPDATER_LOCK";
        if let Some(path) = env::var_os(OWNER) {
            let _guard = try_lock_profile(Path::new(&path)).unwrap();
            println!("profile locked");
            io::stdout().flush().unwrap();
            let mut line = String::new();
            io::stdin().read_line(&mut line).unwrap();
            return;
        }

        let root = Fixture::new();
        let profile = root.0.join("conest_data");
        let path = profile.join("conest.lock");
        let stage = profile.join("updates/staging");
        let app = root.0.join("conest");
        fs::create_dir_all(&stage).unwrap();
        fs::write(&path, "999999\n").unwrap();
        fs::write(&app, "installed").unwrap();
        fs::write(stage.join("conest"), "next").unwrap();
        let mut config = Config {
            staging_dir: stage,
            bundle_dir: root.0.clone(),
            app_binary: "conest".to_owned(),
            data_root: Some(profile),
        };
        let mut owner = Command::new(env::current_exe().unwrap())
            .args([
                "--exact",
                "tests::live_profile_blocks_changes_but_stale_lock_allows_upgrade",
                "--nocapture",
            ])
            .env(OWNER, &path)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut output = BufReader::new(owner.stdout.take().unwrap());
        assert!(
            (&mut output)
                .lines()
                .any(|line| line.unwrap().ends_with("profile locked"))
        );
        for root_arg in [config.data_root.clone(), None] {
            config.data_root = root_arg;
            assert!(
                apply_update(&config, 1)
                    .unwrap_err()
                    .contains("lock profile")
            );
            assert_eq!(fs::read_to_string(&app).unwrap(), "installed");
            assert!(path.exists());
        }
        drop(owner.stdin.take());
        assert!(owner.wait().unwrap().success());
        apply_update(&config, 1).unwrap();
        assert_eq!(fs::read_to_string(&app).unwrap(), "next");
        assert_eq!(fs::read_to_string(&path).unwrap(), "999999\n");
    }

    #[test]
    fn interrupted_copy_keeps_previous_install_and_can_be_retried() {
        let root = Fixture::new();
        let source = root.0.join("staged");
        let app = root.0.join("conest");
        let temp = root.0.join(".conest.updating");
        fs::write(&app, "previous").unwrap();
        fs::write(&temp, "interrupted").unwrap();
        assert!(copy_file(&source, &app, false).is_err());
        assert_eq!(fs::read_to_string(&app).unwrap(), "previous");
        fs::write(&source, "next").unwrap();
        fs::write(&temp, "interrupted").unwrap();
        copy_file(&source, &app, false).unwrap();
        assert_eq!(fs::read_to_string(&app).unwrap(), "next");
        assert!(!temp.exists());
    }

    #[cfg(windows)]
    #[test]
    fn retry_after_windows_sharing_violation_keeps_previous_binary() {
        let root = Fixture::new();
        let source = root.0.join("staged");
        let app = root.0.join("conest.exe");
        fs::write(&source, "next").unwrap();
        fs::write(&app, "previous").unwrap();
        let busy = fs::OpenOptions::new()
            .read(true)
            .share_mode(1)
            .open(&app)
            .unwrap();
        assert!(copy_file(&source, &app, false).is_err());
        assert_eq!(fs::read_to_string(&app).unwrap(), "previous");
        drop(busy);
        copy_file(&source, &app, false).unwrap();
        assert_eq!(fs::read_to_string(&app).unwrap(), "next");
    }

    #[test]
    fn portable_upgrade_keeps_profile_and_staging_across_retries() {
        let root = Fixture::new();
        let profile = root.0.join("conest_data");
        let stage = profile.join("updates/nightly/staging/conest");
        fs::create_dir_all(stage.join("data")).unwrap();
        fs::create_dir_all(root.0.join("data")).unwrap();
        fs::write(root.0.join("data/obsolete"), "old resource").unwrap();
        fs::write(root.0.join("conest"), "previous").unwrap();
        fs::write(root.0.join("notes.txt"), "mine").unwrap();
        for name in ["conest.vault", "key", "profile.json", "receipt"] {
            fs::write(profile.join(name), name).unwrap();
        }
        fs::write(stage.join("conest"), "next").unwrap();
        fs::write(stage.join("data/resource"), "new").unwrap();
        for _ in 0..2 {
            let result = sync_directories(&stage, &root.0);
            assert!(profile.join("conest.vault").is_file());
            result.unwrap();
            for name in ["conest.vault", "key", "profile.json", "receipt"] {
                assert_eq!(fs::read_to_string(profile.join(name)).unwrap(), name);
            }
            assert_eq!(
                fs::read_to_string(root.0.join("notes.txt")).unwrap(),
                "mine"
            );
            assert_eq!(fs::read_to_string(root.0.join("conest")).unwrap(), "next");
            assert!(stage.join("conest").exists());
            assert!(root.0.join("data/resource").exists());
            assert!(!root.0.join("data/obsolete").exists());
        }
    }

    #[test]
    fn reject_profile_in_package_before_changing_bundle() {
        for name in ["conest_data", "Conest_Data", "CONEST_DATA."] {
            let root = Fixture::new();
            let stage = root.0.join("stage");
            let bundle = root.0.join("bundle");
            fs::create_dir_all(stage.join(name)).unwrap();
            fs::create_dir_all(bundle.join("conest_data")).unwrap();
            fs::write(bundle.join("app"), "previous").unwrap();
            fs::write(bundle.join("conest_data/key"), "original").unwrap();
            fs::write(stage.join("app"), "next").unwrap();
            fs::write(stage.join(name).join("key"), "wrong").unwrap();
            assert!(sync_directories(&stage, &bundle).is_err());
            assert_eq!(fs::read_to_string(bundle.join("app")).unwrap(), "previous");
            assert_eq!(
                fs::read_to_string(bundle.join("conest_data/key")).unwrap(),
                "original"
            );
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn restore_execute_access_only_for_the_bundled_bridge() {
        let root = Fixture::new();
        let stage = root.0.join("stage");
        let bundle = root.0.join("bundle");
        fs::create_dir_all(stage.join("data")).unwrap();
        fs::create_dir_all(&bundle).unwrap();
        for name in ["lyrebird", "data/lyrebird", "notice"] {
            fs::write(stage.join(name), "fixture").unwrap();
            fs::set_permissions(stage.join(name), fs::Permissions::from_mode(0o640)).unwrap();
        }
        sync_directories(&stage, &bundle).unwrap();
        let mode = |name| {
            fs::metadata(bundle.join(name))
                .unwrap()
                .permissions()
                .mode()
                & 0o777
        };
        assert_eq!(mode("lyrebird"), 0o740);
        assert_eq!(mode("data/lyrebird"), 0o640);
        assert_eq!(mode("notice"), 0o640);
    }
}
