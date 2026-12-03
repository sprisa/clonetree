use super::*;
use std::{
    fs,
    path::PathBuf,
    sync::atomic::{AtomicUsize, Ordering},
};

/// A new directory in the temporary directory, which has to be on a filesystem
/// that can clone. Where it cannot, tests that clone are skipped, unless
/// CLONETREE_TEST_REQUIRE is set.
struct TempDir(PathBuf);

impl TempDir {
    fn new() -> TempDir {
        static COUNT: AtomicUsize = AtomicUsize::new(0);
        let n = COUNT.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("clonefile-test-{}-{n}", std::process::id()));
        fs::create_dir(&path).unwrap();
        TempDir(path)
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    /// Whether cloning works here.
    fn clones(&self) -> bool {
        fs::write(self.path("probe"), "probe").unwrap();
        match clone(self.path("probe"), self.path("probe-clone")) {
            Ok(()) => true,
            Err(Error::OperationUnsupported)
                if std::env::var_os("CLONETREE_TEST_REQUIRE").is_none() =>
            {
                eprintln!("skipped: {} cannot clone", self.0.display());
                false
            }
            Err(err) => panic!("cloning in {}: {err}", self.0.display()),
        }
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn every_error_has_a_variant() {
    let mut code = 1;
    while let Some(name) = native::error_name(code) {
        let err = Error::named(name).unwrap_or_else(|| panic!("no variant for {name}"));
        assert_eq!(err.name(), name);
        code += 1;
    }
    assert!(code > 20, "only {} errors", code - 1);
}

#[test]
fn clones_a_file() {
    let dir = TempDir::new();
    if !dir.clones() {
        return;
    }
    fs::write(dir.path("file"), "data").unwrap();
    clone(dir.path("file"), dir.path("copy")).unwrap();
    assert_eq!(fs::read_to_string(dir.path("copy")).unwrap(), "data");
    fs::write(dir.path("copy"), "changed").unwrap();
    assert_eq!(fs::read_to_string(dir.path("file")).unwrap(), "data");
}

#[test]
fn clones_a_directory() {
    let dir = TempDir::new();
    if !dir.clones() {
        return;
    }
    fs::create_dir_all(dir.path("src/sub")).unwrap();
    fs::write(dir.path("src/sub/file"), "nested").unwrap();
    std::os::unix::fs::symlink("sub/file", dir.path("src/link")).unwrap();
    clone(dir.path("src"), dir.path("copy")).unwrap();
    assert_eq!(
        fs::read_to_string(dir.path("copy/sub/file")).unwrap(),
        "nested"
    );
    assert_eq!(
        fs::read_link(dir.path("copy/link")).unwrap(),
        PathBuf::from("sub/file")
    );
}

#[test]
fn never_replaces_anything() {
    let dir = TempDir::new();
    if !dir.clones() {
        return;
    }
    fs::write(dir.path("file"), "data").unwrap();
    fs::write(dir.path("existing"), "keep").unwrap();
    assert_eq!(
        clone(dir.path("file"), dir.path("existing")),
        Err(Error::PathAlreadyExists)
    );
    assert_eq!(fs::read_to_string(dir.path("existing")).unwrap(), "keep");
}

#[test]
fn reports_errors() {
    let dir = TempDir::new();
    let err = clone(dir.path("missing"), dir.path("copy")).unwrap_err();
    assert_eq!(err, Error::FileNotFound);
    assert_eq!(err.to_string(), "FileNotFound");
    assert_eq!(io::Error::from(err).kind(), io::ErrorKind::NotFound);
    assert_eq!(clone("a\0b", dir.path("copy")), Err(Error::BadPathName));
}
