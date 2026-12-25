use super::*;
use std::{
    fs,
    sync::atomic::{AtomicUsize, Ordering},
    thread,
};

/// A new project in the temporary directory, which has to be on a filesystem
/// that can clone. Where it cannot, tests that clone are skipped, unless
/// CLONETREE_TEST_REQUIRE is set.
struct Project(PathBuf);

impl Project {
    fn new() -> Project {
        static COUNT: AtomicUsize = AtomicUsize::new(0);
        let n = COUNT.fetch_add(1, Ordering::Relaxed);
        let path =
            std::env::temp_dir().join(format!("libclonetree-test-{}-{n}", std::process::id()));
        fs::create_dir(&path).unwrap();
        let project = Project(path);
        project.write("README.md", "readme");
        for i in 0..200 {
            project.write(&format!("src/sub-{}/file-{i}", i % 10), &i.to_string());
        }
        project
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    fn write(&self, name: &str, data: &str) {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, data).unwrap();
    }

    /// Writes this many bytes, so that the filesystem knows what they use.
    fn write_synced(&self, name: &str, size: usize) {
        self.write(name, &"x".repeat(size));
        fs::File::open(self.path(name)).unwrap().sync_all().unwrap();
    }

    /// Whether cloning works here.
    fn clones(&self) -> bool {
        match new(&self.0, "probe", NewOptions::default()) {
            Ok(_) => {
                delete(&self.0, "probe", DeleteOptions::default()).unwrap();
                true
            }
            Err(err)
                if err.kind() == ErrorKind::OperationUnsupported
                    && std::env::var_os("CLONETREE_TEST_REQUIRE").is_none() =>
            {
                eprintln!("skipped: {} cannot clone", self.0.display());
                false
            }
            Err(err) => panic!("cloning in {}: {err}", self.0.display()),
        }
    }
}

impl Drop for Project {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn every_error_has_a_kind() {
    let mut code = 1;
    while let Some(name) = native::error_name(code) {
        let kind = ErrorKind::named(name).unwrap_or_else(|| panic!("no ErrorKind for {name}"));
        assert_eq!(kind.name(), name);
        code += 1;
    }
    assert!(code > 20, "only {} errors", code - 1);
}

#[test]
fn creates_lists_measures_and_deletes() {
    let project = Project::new();
    if !project.clones() {
        return;
    }

    let mut reports = Vec::new();
    let created = new(
        &project.0,
        "feature",
        NewOptions {
            progress: Some(&mut |p| reports.push(p.clone())),
            ..Default::default()
        },
    )
    .unwrap();
    let path = project.path("clonetree/feature.clonetree");
    assert_eq!(
        created.snapshot,
        Snapshot {
            id: "feature".into(),
            path: path.clone()
        }
    );
    assert_eq!(created.entries, 213); // 200 files, 10 + 1 directories, README.md and the root.
    assert_eq!(
        fs::read_to_string(path.join("src/sub-3/file-13")).unwrap(),
        "13"
    );
    let last = reports.last().expect("no progress");
    assert_eq!(
        (last.cloned, last.total),
        (created.entries, Some(created.entries))
    );

    assert_eq!(list(&project.0).unwrap(), vec![created.snapshot.clone()]);

    let mut measured = Vec::new();
    let infos = info(
        &project.0,
        InfoOptions {
            progress: Some(&mut |infos| measured.push(infos.to_vec())),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(infos.len(), 1);
    assert_eq!(infos[0].snapshot, created.snapshot);
    assert_eq!(
        (infos[0].state, infos[0].entries, infos[0].size),
        (State::Done, created.entries, created.size)
    );
    assert_eq!(measured.last(), Some(&infos));
    let sizes = info(
        &project.0,
        InfoOptions {
            size_only: true,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(sizes[0].private_size, None);

    let mut removed = 0;
    delete(
        &project.0,
        "feature",
        DeleteOptions {
            progress: Some(&mut |n| removed = n),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(
        removed >= created.entries,
        "removed {removed} of {}",
        created.entries
    );
    assert!(!path.exists());
    assert_eq!(list(&project.0).unwrap(), vec![]);
}

#[test]
fn finds_what_uses_the_most() {
    let project = Project::new();
    if !project.clones() {
        return;
    }
    let other = project.path("other");
    new(&project.0, "x", NewOptions::default()).unwrap();
    let options = NewOptions {
        dir: Some(&other),
        ..Default::default()
    };
    new(&project.0, "x", options).unwrap();
    for snapshot in ["clonetree/x.clonetree", "other/x.clonetree"] {
        for i in 0..12 {
            project.write_synced(&format!("{snapshot}/out/{i}"), 256 << 10);
        }
        project.write_synced(&format!("{snapshot}/README.md"), 1 << 20);
    }
    let entry = |path: &str, directory, private_size, missing_size| UsageEntry {
        path: path.into(),
        directory,
        private_size,
        missing_size,
    };
    let usage = super::usage(&project.0, "x").unwrap();
    assert!(usage.private_size >= 4 << 20);
    assert_eq!(
        usage.entries,
        [
            entry("out", true, 3 << 20, Some(3 << 20)),
            entry("README.md", false, 1 << 20, Some(0))
        ]
    );
    // It is not known where the project is.
    let elsewhere = super::usage(&other, "x").unwrap();
    assert!(elsewhere.entries.iter().all(|e| e.missing_size.is_none()));
    assert_eq!(elsewhere.entries.len(), 2);
    let err = super::usage(&project.0, "missing").unwrap_err();
    assert_eq!(err.kind(), ErrorKind::FileNotFound);
}

#[test]
fn compacts() {
    let project = Project::new();
    if !project.clones() {
        return;
    }
    new(&project.0, "x", NewOptions::default()).unwrap();
    for name in ["same", "clonetree/x.clonetree/same"] {
        project.write_synced(name, 1 << 20);
    }
    let want = [CompactedSnapshot {
        id: "x".into(),
        files: 1,
        size: 1 << 20,
        entries: vec![CompactedEntry {
            path: "same".into(),
            directory: false,
            size: 1 << 20,
        }],
    }];
    assert_eq!(compact(&project.0, true).unwrap(), want);
    assert_eq!(compact(&project.0, false).unwrap(), want);
    assert_eq!(compact(&project.0, false).unwrap(), []);
    let copy = fs::read(project.path("clonetree/x.clonetree/same")).unwrap();
    assert_eq!(copy, vec![b'x'; 1 << 20]);

    project.write("other/x.clonetree/file", "x");
    let err = compact(project.path("other"), true).unwrap_err();
    assert_eq!(err.kind(), ErrorKind::OperationUnsupported);
}

#[test]
fn creates_in_another_directory() {
    let project = Project::new();
    if !project.clones() {
        return;
    }
    let dir = project.path("elsewhere");
    let created = new(
        &project.0,
        "x",
        NewOptions {
            dir: Some(&dir),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(created.snapshot.path, dir.join("x.clonetree"));
    assert!(dir.join("x.clonetree/README.md").exists());
    assert_eq!(list(&dir).unwrap(), vec![created.snapshot]);
}

#[test]
fn cancels() {
    let project = Project::new();
    if !project.clones() {
        return;
    }
    let canceled = Cancel::new();
    canceled.cancel();
    let err = new(
        &project.0,
        "x",
        NewOptions {
            cancel: Some(&canceled),
            ..Default::default()
        },
    )
    .unwrap_err();
    assert_eq!(err.kind(), ErrorKind::Canceled);
    assert!(!project.path("clonetree/x.clonetree").exists());

    // Canceled from another thread while it runs, if it has not finished by
    // then. Either way, nothing is left behind.
    let cancel = Cancel::new();
    let result = thread::scope(|s| {
        let other = cancel.clone();
        s.spawn(move || other.cancel());
        new(
            &project.0,
            "y",
            NewOptions {
                cancel: Some(&cancel),
                progress: Some(&mut |_| {}),
                ..Default::default()
            },
        )
    });
    match result {
        Ok(_) => assert!(project.path("clonetree/y.clonetree").exists()),
        Err(err) => {
            assert_eq!(err.kind(), ErrorKind::Canceled);
            assert!(!err.left_behind());
            assert!(!project.path("clonetree/y.clonetree").exists());
        }
    }
}

#[test]
fn reports_errors_with_their_paths() {
    let project = Project::new();
    let err = new(&project.0, "not valid", NewOptions::default()).unwrap_err();
    assert_eq!(
        (err.kind(), err.path()),
        (ErrorKind::InvalidId, Some(Path::new("not valid")))
    );
    assert_eq!(err.to_string(), "not valid: InvalidId");
    assert_eq!(io::Error::from(err).kind(), io::ErrorKind::InvalidInput);

    let err = delete(&project.0, "missing", DeleteOptions::default()).unwrap_err();
    assert_eq!(err.kind(), ErrorKind::FileNotFound);
    assert!(
        err.path().is_some_and(|p| p.ends_with("missing.clonetree")),
        "{err}"
    );

    assert_eq!(list(project.path("missing")).unwrap(), vec![]);
    assert_eq!(list("a\0b").unwrap_err().kind(), ErrorKind::BadPathName);
    assert_eq!(
        new(&project.0, "a\0b", NewOptions::default())
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidId
    );
}

/// A panic in a callback cancels the job, if it is still running, and frees
/// it. This project clones quickly, so it may have finished, but there is
/// never part of a snapshot.
#[test]
fn a_panicking_callback_leaves_all_or_nothing() {
    let project = Project::new();
    if !project.clones() {
        return;
    }
    let result = std::panic::catch_unwind(|| {
        new(
            &project.0,
            "x",
            NewOptions {
                progress: Some(&mut |_| panic!("stop")),
                ..Default::default()
            },
        )
    });
    assert!(result.is_err());
    let path = project.path("clonetree/x.clonetree");
    assert!(!path.exists() || path.join("src/sub-9/file-199").exists());
}
