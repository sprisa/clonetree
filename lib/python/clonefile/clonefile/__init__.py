"""Copy-on-write clones of files and directories, on macOS (APFS) and on Linux
filesystems with reflinks, such as XFS and Btrfs. A clone shares the original's
data on disk, so only data that changes later in either copy takes new space.

>>> import clonefile
>>> clonefile.clone("src", "src-copy")

This is libclonefile, which the clonetree CLI uses, built from Zig, and called
with ctypes. It runs on macOS and Linux, on x86_64 and arm64, with glibc or
musl. Elsewhere, clone raises Error with code "OperationUnsupported".
"""

from __future__ import annotations

import ctypes
import errno
import glob
import os
import platform
import sys
from typing import Literal

__all__ = ["Error", "ErrorCode", "clone"]

ErrorCode = Literal[
    "AccessDenied",
    "BadPathName",
    # The source and destination are on different filesystems.
    "CrossDevice",
    # Cloning a directory into itself would never end.
    "DestinationInsideSource",
    "DeviceBusy",
    "DirNotEmpty",
    "DiskQuota",
    "FileBusy",
    "FileNotFound",
    "FileTooBig",
    "InputOutput",
    "IsDir",
    "LinkQuotaExceeded",
    "NameTooLong",
    "NoDevice",
    "NoSpaceLeft",
    "NotDir",
    # The filesystem cannot clone, or there is no library for this platform.
    "OperationUnsupported",
    "OutOfMemory",
    "PathAlreadyExists",
    "PermissionDenied",
    "ProcessFdQuotaExceeded",
    "ReadOnlyFileSystem",
    "SymLinkLoop",
    "SystemFdQuotaExceeded",
    "SystemResources",
    "Unexpected",
    # The source is not a regular file or a directory, or has something in it
    # that is not one of those or a symlink.
    "UnsupportedFileType",
]
"""Why clone failed. The names are those of Zig's standard library."""

# The errno for each code that has one, where this platform has it.
_ERRNOS = {
    code: getattr(errno, name)
    for code, name in {
        "AccessDenied": "EACCES",
        "BadPathName": "EINVAL",
        "CrossDevice": "EXDEV",
        "DeviceBusy": "EBUSY",
        "DirNotEmpty": "ENOTEMPTY",
        "DiskQuota": "EDQUOT",
        "FileBusy": "ETXTBSY",
        "FileNotFound": "ENOENT",
        "FileTooBig": "EFBIG",
        "InputOutput": "EIO",
        "IsDir": "EISDIR",
        "LinkQuotaExceeded": "EMLINK",
        "NameTooLong": "ENAMETOOLONG",
        "NoDevice": "ENODEV",
        "NoSpaceLeft": "ENOSPC",
        "NotDir": "ENOTDIR",
        "OperationUnsupported": "EOPNOTSUPP",
        "OutOfMemory": "ENOMEM",
        "PathAlreadyExists": "EEXIST",
        "PermissionDenied": "EPERM",
        "ProcessFdQuotaExceeded": "EMFILE",
        "ReadOnlyFileSystem": "EROFS",
        "SymLinkLoop": "ELOOP",
        "SystemFdQuotaExceeded": "ENFILE",
    }.items()
    if hasattr(errno, name)
}


class Error(OSError):
    """Why clone failed. code is the error's name, which is also its message,
    and errno is the closest errno, if there is one."""

    code: ErrorCode

    def __init__(self, code: ErrorCode):
        if code in _ERRNOS:
            super().__init__(_ERRNOS[code], code)
        else:
            super().__init__(code)
        self.code = code


def _load() -> ctypes.CDLL | None:
    """The library: in the package, in a wheel for this platform, or in
    ../libs, where `zig build python` builds it in a clone of the repository.
    On Linux, the glibc build fails to load where there is only musl, so the
    musl build is tried next."""
    name = "libclonefile.dylib" if sys.platform == "darwin" else "libclonefile.so"
    here = os.path.dirname(os.path.abspath(__file__))
    paths = [os.path.join(here, name)]
    for tag in {"darwin": ["macosx"], "linux": ["manylinux", "musllinux"]}.get(sys.platform, []):
        paths += glob.glob(os.path.join(here, "..", "libs", f"{tag}_*_{platform.machine()}", name))
    for path in paths:
        try:
            lib = ctypes.CDLL(path)
        except OSError:
            continue
        lib.clonefile_clone.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        lib.clonefile_clone.restype = ctypes.c_int
        lib.clonefile_error_name.argtypes = [ctypes.c_int]
        lib.clonefile_error_name.restype = ctypes.c_char_p
        return lib
    return None


_lib = _load()


def _path(path: str | bytes | os.PathLike[str] | os.PathLike[bytes]) -> bytes:
    encoded = os.fsencode(path)
    if b"\0" in encoded:
        raise Error("BadPathName")
    return encoded


def clone(
    src: str | bytes | os.PathLike[str] | os.PathLike[bytes],
    dst: str | bytes | os.PathLike[str] | os.PathLike[bytes],
) -> None:
    """Clones src, a regular file or a directory with everything in it, to dst.

    It:

    - never falls back to copying data;
    - never replaces anything: dst must not exist, but its parent must;
    - does not follow a symlink at the end of src, or clone the link itself;
    - removes what it created if it fails, if it can;
    - lets other threads run meanwhile.

    Clones keep permissions, except that regular files lose set-user-ID and
    set-group-ID. Regular files also keep their modification times.
    Directories do on Linux, but not always on macOS. macOS also keeps extended
    attributes and file flags, and Linux does not. Hard links become separate
    files.

    macOS clones a whole directory in one system call. Linux clones each file
    in turn, and fails if it finds anything other than regular files,
    directories and symlinks.

    Raises Error if it fails.
    """
    if _lib is None:
        raise Error("OperationUnsupported")
    code = _lib.clonefile_clone(_path(src), _path(dst))
    if code:
        name = _lib.clonefile_error_name(code)
        raise Error(name.decode() if name else "Unexpected")


def _error_names() -> list[str]:
    """The names of every error the library has, for the tests."""
    names: list[str] = []
    while _lib is not None and (name := _lib.clonefile_error_name(len(names) + 1)):
        names.append(name.decode())
    return names

