//! Copy-on-write snapshots of a project directory, the same ones the clonetree
//! CLI makes, on macOS (APFS) and on Linux filesystems with reflinks, such as
//! XFS and Btrfs. The snapshot `feature` of a project is the directory
//! `clonetree/feature.clonetree` inside it. It shares the project's data on
//! disk, so only data that changes later takes new space.
//!
//! ```no_run
//! use clonetree::{DeleteOptions, InfoOptions, NewOptions};
//!
//! // Snapshot the current directory into clonetree/feature.clonetree.
//! let created = clonetree::new(".", "feature", NewOptions::default())?;
//!
//! // List, measure and delete snapshots.
//! let snapshots = clonetree::list(".")?;
//! let infos = clonetree::info(".", InfoOptions::default())?;
//! clonetree::delete(".", "feature", DeleteOptions::default())?;
//! # Ok::<(), clonetree::Error>(())
//! ```
//!
//! [`new`], [`info`] and [`delete`] use several threads. They block until they
//! are done, and can report progress and be canceled meanwhile:
//!
//! ```no_run
//! use clonetree::{Cancel, NewOptions};
//!
//! let cancel = Cancel::new(); // Clone it, and call cancel() from any thread.
//! let mut progress = |p: &clonetree::Progress| println!("{} entries cloned", p.cloned);
//! clonetree::new(".", "feature", NewOptions {
//!     progress: Some(&mut progress),
//!     cancel: Some(&cancel),
//!     ..Default::default()
//! })?;
//! # Ok::<(), clonetree::Error>(())
//! ```
//!
//! This is libclonetree, which the clonetree CLI uses, built from Zig. It runs
//! on macOS and Linux, on x86_64 and aarch64, with glibc or musl. Elsewhere it
//! builds, and every function returns [`ErrorKind::OperationUnsupported`].
//! None of the functions follow symlinks out of a project or a snapshot.

use std::{
    fmt, io,
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

#[cfg_attr(native, path = "native.rs")]
#[cfg_attr(not(native), path = "unsupported.rs")]
mod native;

#[cfg(all(test, native))]
mod tests;

/// Clones everything in `project`, except snapshots, to a new snapshot with
/// this ID, in `project`'s clonetree directory, unless
/// [`options.dir`](NewOptions::dir) says where. It creates that directory if
/// necessary.
///
/// It clones files, directories and symlinks, with their modes and
/// modification times. A special file, such as a FIFO, makes it fail. If it
/// fails, or is canceled, it removes the new snapshot before it returns. If
/// that fails too, the error's [`left_behind`](Error::left_behind) is true, and
/// deleting the snapshot removes the rest.
pub fn new(project: impl AsRef<Path>, id: &str, options: NewOptions) -> Result<Created, Error> {
    native::new(project.as_ref(), id, options)
}

/// Returns the snapshots in `dir` or, if it has none, in its clonetree
/// directory, in the order of their directories' names. A missing directory
/// has none. It does not read the snapshots, so it is quick.
pub fn list(dir: impl AsRef<Path>) -> Result<Vec<Snapshot>, Error> {
    native::list(dir.as_ref())
}

/// Measures the snapshots that [`list`] returns, in that order. It mostly
/// finishes them in order too. If measuring one fails, or it is canceled, it
/// returns an error and no snapshots.
pub fn info(dir: impl AsRef<Path>, options: InfoOptions) -> Result<Vec<SnapshotInfo>, Error> {
    native::info(dir.as_ref(), options)
}

/// Finds what uses the most in the snapshot with this ID, which can be in `dir`
/// or in its clonetree directory. It reads the whole snapshot.
pub fn usage(dir: impl AsRef<Path>, id: &str) -> Result<SnapshotUsage, Error> {
    native::usage(dir.as_ref(), id)
}

/// Makes files in the snapshots in `dir`, or in its clonetree directory, share
/// the project's data again, where they have come to be the same as the
/// project's but use space of their own. Returns the snapshots that it did
/// something in. With `dry_run`, it changes nothing, and returns what it would
/// do.
///
/// It compares all of each file's contents first, and leaves alone files under
/// 64 KiB and those that it cannot share without losing something, such as
/// extended attributes. It fails with [`ErrorKind::OperationUnsupported`] if the
/// snapshots are not in a project's clonetree directory.
///
/// On macOS, it replaces files. So a program that has one open keeps the old
/// one, and what it writes there is lost. If it fails, every file is as it was or
/// shares the project's data, and calling it again does the rest.
pub fn compact(dir: impl AsRef<Path>, dry_run: bool) -> Result<Vec<CompactedSnapshot>, Error> {
    native::compact(dir.as_ref(), dry_run)
}

/// Deletes the snapshot with this ID, and any changes in it. It can be in `dir`
/// or in its clonetree directory.
///
/// If it fails, or is canceled, it can have removed part of it. Deleting it
/// again removes the rest.
pub fn delete(dir: impl AsRef<Path>, id: &str, options: DeleteOptions) -> Result<(), Error> {
    native::delete(dir.as_ref(), id, options)
}

/// A snapshot: a directory named after its ID, such as `feature.clonetree`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Snapshot {
    pub id: String,
    /// It starts with the directory that the function was given.
    pub path: PathBuf,
}

/// Options for [`new`].
#[derive(Default)]
pub struct NewOptions<'a> {
    /// The directory to create the snapshot in, if not the project's clonetree
    /// directory.
    pub dir: Option<&'a Path>,
    /// Called about 20 times a second, and once more at the end, from the
    /// thread that called [`new`], which waits for it to return.
    pub progress: Option<&'a mut dyn FnMut(&Progress)>,
    pub cancel: Option<&'a Cancel>,
}

/// A snapshot that [`new`] created.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Created {
    pub snapshot: Snapshot,
    /// How many files, directories and symlinks are in it.
    pub entries: u64,
    /// The size of its files.
    pub size: u64,
    /// How much less free space there is than before, if that is known. It is
    /// only an estimate, as it includes what everything else did meanwhile.
    pub added_size: Option<u64>,
}

/// How far [`new`] is. Entries are files, directories and symlinks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Progress {
    pub phase: Phase,
    /// The name of the directory that is being cloned in one call or checked,
    /// or empty.
    pub current: String,
    /// Entries cloned so far, except that those in directories cloned in one
    /// call are added as they are checked.
    pub cloned: u64,
    /// The size of the cloned files.
    pub cloned_size: u64,
    /// How many entries there are to clone, if that is known. The project can
    /// change after they are counted.
    pub total: Option<u64>,
    /// Once it is done, how much less free space there is, if that is known.
    pub added_size: Option<u64>,
    /// Whether directories may be cloned in one call, so that `cloned` does
    /// not increase steadily.
    pub whole: bool,
    /// Entries removed so far, if it failed or was canceled.
    pub removed: u64,
}

/// What [`new`] is doing.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Phase {
    Waiting,
    /// Counting what there is to clone.
    Counting,
    Cloning,
    /// Reading a directory that was cloned in one call.
    Checking,
    /// Removing the snapshot, as it failed or was canceled.
    Removing,
}

/// Options for [`info`].
#[derive(Default)]
pub struct InfoOptions<'a> {
    /// Leaves out private sizes, which is faster.
    pub size_only: bool,
    /// Called about 20 times a second once the snapshots are found, and once
    /// more at the end, with every snapshot, from the thread that called
    /// [`info`], which waits for it to return.
    #[allow(clippy::type_complexity)]
    pub progress: Option<&'a mut dyn FnMut(&[SnapshotInfo])>,
    pub cancel: Option<&'a Cancel>,
}

/// A snapshot's sizes, so far or, once it is done, in full.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SnapshotInfo {
    pub snapshot: Snapshot,
    pub state: State,
    /// The size of its files, as copying them would take.
    pub size: u64,
    /// What only it uses, and so what deleting it would free, roughly. It does
    /// not include the filesystem's own data. It is `None` if it is not known,
    /// which it can become while measuring, or with
    /// [`size_only`](InfoOptions::size_only).
    pub private_size: Option<u64>,
    /// Files, directories and others found in it.
    pub entries: u64,
    /// How long it has been measured for, or took.
    pub elapsed: Duration,
}

/// How far measuring a snapshot is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum State {
    Waiting,
    Measuring,
    Done,
    Failed,
}

/// What a snapshot uses that nothing else does.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SnapshotUsage {
    /// What deleting it would free, roughly. It does not include the
    /// filesystem's own data.
    pub private_size: u64,
    /// The files and directories that use most of it, up to 10, with the largest
    /// first. None is in another, so what they do not add up to is elsewhere.
    pub entries: Vec<UsageEntry>,
}

/// A file or directory in a snapshot, and what only the snapshot uses in it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UsageEntry {
    /// Its path in the snapshot.
    pub path: PathBuf,
    /// If so, its sizes include everything in it.
    pub directory: bool,
    pub private_size: u64,
    /// How much of it is in files that the project does not have at the same
    /// path. The rest is in files that differ from the project's. It is `None`
    /// if it is not known where the project is, as the snapshot is not in its
    /// clonetree directory.
    pub missing_size: Option<u64>,
}

/// What [`compact`] did in a snapshot, or would do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompactedSnapshot {
    pub id: String,
    /// How many files share the project's data that did not.
    pub files: u64,
    /// About how much space that frees. What several snapshots share is only in
    /// the first one's, as they free it together.
    pub size: u64,
    /// The files and directories that free most of it, up to 10, with the
    /// largest first. None is in another, so what they do not add up to is
    /// elsewhere.
    pub entries: Vec<CompactedEntry>,
}

/// A file or directory in a snapshot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompactedEntry {
    /// Its path in the snapshot.
    pub path: PathBuf,
    /// If so, its size includes everything in it.
    pub directory: bool,
    pub size: u64,
}

/// Options for [`delete`].
#[derive(Default)]
pub struct DeleteOptions<'a> {
    /// Called about 20 times a second, and once more at the end, with how many
    /// files, directories and others were removed, from the thread that called
    /// [`delete`], which waits for it to return.
    pub progress: Option<&'a mut dyn FnMut(u64)>,
    pub cancel: Option<&'a Cancel>,
}

/// Cancels [`new`], [`info`] or [`delete`] while it runs, from any thread. Its
/// clones cancel the same operations. If it was canceled before one starts,
/// that one returns [`ErrorKind::Canceled`] at once.
#[derive(Clone, Debug, Default)]
pub struct Cancel(Arc<AtomicBool>);

impl Cancel {
    pub fn new() -> Cancel {
        Cancel::default()
    }

    pub fn cancel(&self) {
        self.0.store(true, Ordering::Relaxed);
    }

    pub fn is_canceled(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }
}

/// Why a function failed: its [`kind`](Error::kind), and what it failed on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Error {
    kind: ErrorKind,
    path: Option<PathBuf>,
    left_behind: bool,
}

impl Error {
    pub fn kind(&self) -> ErrorKind {
        self.kind
    }

    /// What it failed on, or an invalid ID, if there is one.
    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    /// Whether part of a snapshot remains, because it could not be removed, or
    /// deleting it stopped partway. Deleting it again removes the rest.
    pub fn left_behind(&self) -> bool {
        self.left_behind
    }
}

impl From<ErrorKind> for Error {
    fn from(kind: ErrorKind) -> Error {
        Error {
            kind,
            path: None,
            left_behind: false,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if let Some(path) = &self.path {
            write!(f, "{}: ", path.display())?;
        }
        f.write_str(self.kind.name())?;
        if self.left_behind {
            f.write_str("; part of the snapshot remains, which deleting it removes")?;
        }
        Ok(())
    }
}

impl std::error::Error for Error {}

impl From<Error> for io::Error {
    fn from(err: Error) -> io::Error {
        io::Error::new(err.kind.io_kind(), err)
    }
}

macro_rules! errors {
    ($($(#[$doc:meta])* $name:ident,)*) => {
        /// What kind of error an [`Error`] is. The names are those of Zig's
        /// standard library, where it has one.
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
        #[non_exhaustive]
        pub enum ErrorKind {
            $($(#[$doc])* $name,)*
        }

        impl ErrorKind {
            /// Its name, such as `"FileNotFound"`.
            pub fn name(self) -> &'static str {
                match self {
                    $(ErrorKind::$name => stringify!($name),)*
                }
            }

            // Unused where there is no library for the target.
            #[cfg_attr(not(native), allow(dead_code))]
            fn named(name: &str) -> Option<ErrorKind> {
                match name {
                    $(stringify!($name) => Some(ErrorKind::$name),)*
                    _ => None,
                }
            }
        }
    };
}

errors! {
    AccessDenied,
    BadPathName,
    Canceled,
    /// A snapshot has to be on the project's filesystem.
    CrossDevice,
    DeviceBusy,
    DirNotEmpty,
    DiskQuota,
    FileBusy,
    FileNotFound,
    FileTooBig,
    InputOutput,
    /// An ID must start with an ASCII letter or digit, and can only have those,
    /// hyphens and underscores, up to 245 of them.
    InvalidId,
    IsDir,
    LinkQuotaExceeded,
    NameTooLong,
    NoDevice,
    NoSpaceLeft,
    NotDir,
    /// The filesystem cannot clone, or libclonetree does not run on this
    /// platform.
    OperationUnsupported,
    OutOfMemory,
    PathAlreadyExists,
    PermissionDenied,
    ProcessFdQuotaExceeded,
    ReadOnlyFileSystem,
    SymLinkLoop,
    SystemFdQuotaExceeded,
    SystemResources,
    Unexpected,
    /// Something in the project is not a regular file, a directory or a
    /// symlink.
    UnsupportedFileType,
}

impl ErrorKind {
    /// The closest [`io::ErrorKind`], as in `io::Error::from(err).kind()`.
    pub fn io_kind(self) -> io::ErrorKind {
        use io::ErrorKind as K;
        match self {
            ErrorKind::AccessDenied | ErrorKind::PermissionDenied => K::PermissionDenied,
            ErrorKind::BadPathName | ErrorKind::InvalidId => K::InvalidInput,
            ErrorKind::CrossDevice => K::CrossesDevices,
            ErrorKind::DeviceBusy | ErrorKind::FileBusy => K::ResourceBusy,
            ErrorKind::DirNotEmpty => K::DirectoryNotEmpty,
            ErrorKind::DiskQuota => K::QuotaExceeded,
            ErrorKind::FileNotFound => K::NotFound,
            ErrorKind::FileTooBig => K::FileTooLarge,
            ErrorKind::IsDir => K::IsADirectory,
            ErrorKind::LinkQuotaExceeded => K::TooManyLinks,
            ErrorKind::NameTooLong => K::InvalidFilename,
            ErrorKind::NoSpaceLeft => K::StorageFull,
            ErrorKind::NotDir => K::NotADirectory,
            ErrorKind::OperationUnsupported | ErrorKind::UnsupportedFileType => K::Unsupported,
            ErrorKind::OutOfMemory => K::OutOfMemory,
            ErrorKind::PathAlreadyExists => K::AlreadyExists,
            ErrorKind::ReadOnlyFileSystem => K::ReadOnlyFilesystem,
            _ => K::Other,
        }
    }
}

impl fmt::Display for ErrorKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}
