use std::fs;
use std::io::{Error, ErrorKind, Read, Write};
use std::path::Path;

use sha2::{Digest, Sha256};

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

/// Hash the same bytes that will be written, before replacing either file.
pub fn sync_install_dir(
    mut image: fs::File,
    helper: &str,
    source_core: &Path,
    destination: &Path,
    core: &str,
    core_sha256: &str,
) -> Result<(), Error> {
    if core_sha256.is_empty() {
        return Err(Error::other("expected Core SHA256 is empty"));
    }
    let mut helper_bytes = Vec::new();
    image.read_to_end(&mut helper_bytes)?;
    let core_bytes = fs::read(source_core)?;
    if sha256_hex(&core_bytes) != core_sha256 {
        return Err(Error::other("Core executable SHA256 mismatch"));
    }
    fs::create_dir_all(destination)?;
    for (name, bytes) in [(helper, helper_bytes), (core, core_bytes)] {
        let target = destination.join(name);
        if fs::read(&target).is_ok_and(|held| held == bytes) {
            continue;
        }
        let staged = destination.join(format!("{name}.new"));
        if let Err(error) = fs::remove_file(&staged) {
            if error.kind() != ErrorKind::NotFound {
                return Err(error);
            }
        }
        let mut file = fs::File::create_new(&staged)?;
        let result = file.write_all(&bytes);
        drop(file);
        if let Err(error) = result {
            let _ = fs::remove_file(&staged);
            return Err(error);
        }
        if let Err(error) = fs::rename(&staged, &target) {
            let _ = fs::remove_file(&staged);
            return Err(error);
        }
    }
    Ok(())
}

/// False when `source` already is `destination`, as when the copy reinstalls itself.
pub fn needs_copy(source: &Path, destination: &Path) -> bool {
    match (fs::canonicalize(source), fs::canonicalize(destination)) {
        (Ok(source), Ok(destination)) => source != destination,
        _ => true,
    }
}

pub fn remove_install_dir(destination: &Path, files: &[&str]) -> Result<(), Error> {
    for name in files {
        if let Err(error) = fs::remove_file(destination.join(name)) {
            if error.kind() != ErrorKind::NotFound {
                return Err(error);
            }
        }
    }
    if let Err(error) = fs::remove_dir(destination) {
        match error.kind() {
            ErrorKind::NotFound | ErrorKind::DirectoryNotEmpty => {}
            _ => return Err(error),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::{Duration, SystemTime};

    const HELPER: &str = "Helper.exe";
    const CORE: &str = "Core.exe";
    const FILES: [&str; 2] = [HELPER, CORE];

    struct Dirs(PathBuf);

    impl Dirs {
        fn new(name: &str) -> Self {
            let root =
                std::env::temp_dir().join(format!("helper-copy-{}-{name}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(root.join("package")).unwrap();
            let dirs = Dirs(root);
            fs::write(dirs.package().join(HELPER), b"helper v1").unwrap();
            fs::write(dirs.package().join(CORE), b"core v1").unwrap();
            dirs
        }

        fn package(&self) -> PathBuf {
            self.0.join("package")
        }

        fn installed(&self) -> PathBuf {
            self.0.join("installed")
        }
    }

    impl Drop for Dirs {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn core_sha256() -> String {
        sha256_hex(b"core v1")
    }

    fn sync(dirs: &Dirs) -> Result<(), Error> {
        sync_install_dir(
            fs::File::open(dirs.package().join(HELPER))?,
            HELPER,
            &dirs.package().join(CORE),
            &dirs.installed(),
            CORE,
            &core_sha256(),
        )
    }

    fn modified(dirs: &Dirs, name: &str) -> SystemTime {
        fs::metadata(dirs.installed().join(name))
            .unwrap()
            .modified()
            .unwrap()
    }

    fn backdate(dirs: &Dirs, name: &str) -> SystemTime {
        let past = SystemTime::UNIX_EPOCH + Duration::from_secs(3600);
        fs::File::options()
            .write(true)
            .open(dirs.installed().join(name))
            .unwrap()
            .set_modified(past)
            .unwrap();
        past
    }

    #[test]
    fn copies_the_helper_and_the_verified_core() {
        let dirs = Dirs::new("copies");
        sync(&dirs).unwrap();
        for (name, bytes) in [(HELPER, "helper v1"), (CORE, "core v1")] {
            assert_eq!(
                fs::read_to_string(dirs.installed().join(name)).unwrap(),
                bytes
            );
        }
    }

    #[test]
    fn leaves_an_up_to_date_copy_alone_and_replaces_a_changed_file() {
        let dirs = Dirs::new("up-to-date");
        sync(&dirs).unwrap();
        let past = backdate(&dirs, CORE);
        fs::write(dirs.package().join(HELPER), b"helper v2").unwrap();
        sync(&dirs).unwrap();
        assert_eq!(modified(&dirs, CORE), past);
        assert_eq!(
            fs::read_to_string(dirs.installed().join(HELPER)).unwrap(),
            "helper v2"
        );
    }

    #[test]
    fn installs_only_the_opened_image_not_another_binary_beside_the_core() {
        let dirs = Dirs::new("image");
        let approved = dirs.0.join("approved.exe");
        fs::write(&approved, b"approved").unwrap();
        sync_install_dir(
            fs::File::open(approved).unwrap(),
            HELPER,
            &dirs.package().join(CORE),
            &dirs.installed(),
            CORE,
            &core_sha256(),
        )
        .unwrap();
        assert_eq!(fs::read(dirs.installed().join(HELPER)).unwrap(), b"approved");
    }

    #[test]
    fn writes_nothing_when_the_core_does_not_match() {
        let dirs = Dirs::new("core-mismatch");
        fs::write(dirs.package().join(CORE), b"swapped core").unwrap();
        assert!(sync(&dirs).is_err());
        assert!(!dirs.installed().exists());
    }

    #[test]
    fn refuses_to_copy_without_an_embedded_core_hash() {
        let dirs = Dirs::new("no-hash");
        assert!(sync_install_dir(
            fs::File::open(dirs.package().join(HELPER)).unwrap(),
            HELPER,
            &dirs.package().join(CORE),
            &dirs.installed(),
            CORE,
            "",
        )
        .is_err());
        assert!(!dirs.installed().exists());
    }

    #[test]
    fn leaves_unrelated_files_alone() {
        let dirs = Dirs::new("stale");
        sync(&dirs).unwrap();
        fs::write(dirs.installed().join("old.dll"), b"old").unwrap();
        sync(&dirs).unwrap();
        assert!(dirs.installed().join("old.dll").exists());
        remove_install_dir(&dirs.installed(), &FILES).unwrap();
        assert!(dirs.installed().join("old.dll").exists());
    }

    #[test]
    fn copies_from_a_copy_only_when_the_folders_differ() {
        let dirs = Dirs::new("same");
        sync(&dirs).unwrap();
        assert!(needs_copy(&dirs.package(), &dirs.installed()));
        assert!(!needs_copy(&dirs.installed(), &dirs.installed()));
        assert!(needs_copy(&dirs.package(), &dirs.0.join("missing")));
    }

    #[test]
    fn removes_the_copy_and_tolerates_a_missing_one() {
        let dirs = Dirs::new("remove");
        sync(&dirs).unwrap();
        remove_install_dir(&dirs.installed(), &FILES).unwrap();
        assert!(!dirs.installed().exists());
        remove_install_dir(&dirs.installed(), &FILES).unwrap();
    }
}
