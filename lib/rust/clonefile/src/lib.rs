//! Copy-on-write clones of files and directories, on macOS (APFS) and on Linux
//! filesystems with reflinks, such as XFS and Btrfs. A clone shares the
//! original's data on disk, so only data that changes later in either copy
//! takes new space.
//!
//! ```no_run
//! clonefile::clone("src", "src-copy")?;
//! # Ok::<(), clonefile::Error>(())
//! ```
//!
//! This is libclonefile, which the clonetree CLI uses, built from Zig. It runs
//! on macOS and Linux, on x86_64 and aarch64, with glibc or musl. Elsewhere it
//! builds, and [`clone`] returns [`Error::OperationUnsupported`].

use std::{fmt, io, path::Path};

/// Clones `src`, a regular file or a directory with everything in it, to
/// `dst`.
///
/// It:
/// - never falls back to copying data;
/// - never replaces anything: `dst` must not exist, but its parent must;
/// - does not follow a symlink at the end of `src`, or clone the link itself;
/// - removes what it created if it fails, if it can;
/// - can be called from several threads at once.
///
/// Clones keep permissions, except that regular files lose set-user-ID and
/// set-group-ID. Regular files also keep their modification times. Directories
/// do on Linux, but not always on macOS. macOS also keeps extended attributes
/// and file flags, and Linux does not. Hard links become separate files.
///
/// macOS clones a whole directory in one system call. Linux clones each file in
/// turn, and fails if it finds anything other than regular files, directories
/// and symlinks. Changes made to `src` during a Linux clone may or may not be
/// included.
pub fn clone(src: impl AsRef<Path>, dst: impl AsRef<Path>) -> Result<(), Error> {
    native::clone(src.as_ref(), dst.as_ref())
}

macro_rules! errors {
    ($($(#[$doc:meta])* $name:ident,)*) => {
        /// Why [`clone`] failed. The names are those of Zig's standard library,
        /// where it has one.
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
        #[non_exhaustive]
        pub enum Error {
            $($(#[$doc])* $name,)*
        }

        impl Error {
            /// Its name, such as `"FileNotFound"`.
            pub fn name(self) -> &'static str {
                match self {
                    $(Error::$name => stringify!($name),)*
                }
            }

            // Unused where there is no library for the target.
            #[cfg_attr(not(native), allow(dead_code))]
            fn named(name: &str) -> Option<Error> {
                match name {
                    $(stringify!($name) => Some(Error::$name),)*
                    _ => None,
                }
            }
        }
    };
}

errors! {
    AccessDenied,
    BadPathName,
    /// The source and destination are on different filesystems.
    CrossDevice,
    DeviceBusy,
    /// Cloning a directory into itself would never end.
    DestinationInsideSource,
    DirNotEmpty,
    DiskQuota,
    FileBusy,
    FileNotFound,
    FileTooBig,
    InputOutput,
    IsDir,
    LinkQuotaExceeded,
    NameTooLong,
    NoDevice,
    NoSpaceLeft,
    NotDir,
    /// The filesystem cannot clone this, or libclonefile does not run on this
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
    /// The source is not a regular file or a directory, or has something in it
    /// that is not one of those or a symlink.
    UnsupportedFileType,
}

impl Error {
    /// The closest [`io::ErrorKind`], as in `io::Error::from(err).kind()`.
    pub fn kind(self) -> io::ErrorKind {
        use io::ErrorKind as K;
        match self {
            Error::AccessDenied | Error::PermissionDenied => K::PermissionDenied,
            Error::BadPathName | Error::DestinationInsideSource => K::InvalidInput,
            Error::CrossDevice => K::CrossesDevices,
            Error::DeviceBusy | Error::FileBusy => K::ResourceBusy,
            Error::DirNotEmpty => K::DirectoryNotEmpty,
            Error::DiskQuota => K::QuotaExceeded,
            Error::FileNotFound => K::NotFound,
            Error::FileTooBig => K::FileTooLarge,
            Error::IsDir => K::IsADirectory,
            Error::LinkQuotaExceeded => K::TooManyLinks,
            Error::NameTooLong => K::InvalidFilename,
            Error::NoSpaceLeft => K::StorageFull,
            Error::NotDir => K::NotADirectory,
            Error::OperationUnsupported | Error::UnsupportedFileType => K::Unsupported,
            Error::OutOfMemory => K::OutOfMemory,
            Error::PathAlreadyExists => K::AlreadyExists,
            Error::ReadOnlyFileSystem => K::ReadOnlyFilesystem,
            _ => K::Other,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

impl std::error::Error for Error {}

impl From<Error> for io::Error {
    fn from(err: Error) -> io::Error {
        io::Error::new(err.kind(), err)
    }
}

#[cfg(native)]
mod native {
    use super::Error;
    use std::{
        ffi::{CStr, CString, c_char, c_int},
        os::unix::ffi::OsStrExt,
        path::Path,
    };

    unsafe extern "C" {
        fn clonefile_clone(src: *const c_char, dst: *const c_char) -> c_int;
        fn clonefile_error_name(code: c_int) -> *const c_char;
    }

    pub fn clone(src: &Path, dst: &Path) -> Result<(), Error> {
        let (src, dst) = (c_path(src)?, c_path(dst)?);
        match unsafe { clonefile_clone(src.as_ptr(), dst.as_ptr()) } {
            0 => Ok(()),
            code => Err(error(code)),
        }
    }

    fn c_path(path: &Path) -> Result<CString, Error> {
        CString::new(path.as_os_str().as_bytes()).map_err(|_| Error::BadPathName)
    }

    pub fn error_name(code: c_int) -> Option<&'static str> {
        let name = unsafe { clonefile_error_name(code) };
        if name.is_null() {
            return None;
        }
        unsafe { CStr::from_ptr(name) }.to_str().ok()
    }

    fn error(code: c_int) -> Error {
        error_name(code)
            .and_then(Error::named)
            .unwrap_or(Error::Unexpected)
    }
}

#[cfg(not(native))]
mod native {
    use super::Error;
    use std::path::Path;

    pub fn clone(_: &Path, _: &Path) -> Result<(), Error> {
        Err(Error::OperationUnsupported)
    }
}

#[cfg(all(test, native))]
mod tests;
