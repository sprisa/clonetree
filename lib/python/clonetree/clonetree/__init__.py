"""Copy-on-write snapshots of a project directory, the same ones the clonetree
CLI makes, on macOS (APFS) and on Linux filesystems with reflinks, such as XFS
and Btrfs. The snapshot `feature` of a project is the directory
`clonetree/feature.clonetree` inside it. It shares the project's data on disk,
so only data that changes later takes new space.

>>> import clonetree
>>> created = clonetree.new(".", "feature")
>>> snapshots = clonetree.list(".")
>>> infos = clonetree.info(".")
>>> clonetree.delete(".", "feature")

new, info and delete use several threads, and let other Python threads run
meanwhile. They return once they are done, and can report progress and be
canceled while they run. Ctrl-C cancels them too, though new only notices it
when it has a progress callback.

This is libclonetree, which the clonetree CLI uses, built from Zig, and called
with ctypes. It runs on macOS and Linux, on x86_64 and arm64, with glibc or
musl. Elsewhere, every function raises Error with code "OperationUnsupported".
None of the functions follow symlinks out of a project or a snapshot.
"""

from __future__ import annotations

import builtins
import ctypes
import errno
import glob
import os
import platform
import sys
from collections.abc import Callable
from dataclasses import dataclass
from typing import Literal

__all__ = [
    "Cancel",
    "CompactedEntry",
    "CompactedSnapshot",
    "Created",
    "Error",
    "ErrorCode",
    "Phase",
    "Progress",
    "Snapshot",
    "SnapshotInfo",
    "SnapshotUsage",
    "State",
    "UsageEntry",
    "compact",
    "delete",
    "info",
    "list",
    "new",
    "usage",
]

PathLike = str | bytes | os.PathLike[str] | os.PathLike[bytes]

Phase = Literal["waiting", "counting", "cloning", "checking", "removing"]
"""What new is doing: "counting" what there is to clone, "checking" a
directory that was cloned in one call, or "removing" the snapshot, as it failed
or was canceled."""

State = Literal["waiting", "measuring", "done", "failed"]
"""How far measuring a snapshot is."""

ErrorCode = Literal[
    "AccessDenied",
    "BadPathName",
    "Canceled",
    # A snapshot has to be on the project's filesystem.
    "CrossDevice",
    "DeviceBusy",
    "DirNotEmpty",
    "DiskQuota",
    "FileBusy",
    "FileNotFound",
    "FileTooBig",
    "InputOutput",
    # An ID must start with an ASCII letter or digit, and can only have those,
    # hyphens and underscores, up to 245 of them.
    "InvalidId",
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
    # Something in the project is not a regular file, a directory or a symlink.
    "UnsupportedFileType",
]
"""Why a function failed. The names are those of Zig's standard library."""

# The errno for each code that has one, where this platform has it.
_ERRNOS = {
    code: getattr(errno, name)
    for code, name in {
        "AccessDenied": "EACCES",
        "BadPathName": "EINVAL",
        "Canceled": "ECANCELED",
        "CrossDevice": "EXDEV",
        "DeviceBusy": "EBUSY",
        "DirNotEmpty": "ENOTEMPTY",
        "DiskQuota": "EDQUOT",
        "FileBusy": "ETXTBSY",
        "FileNotFound": "ENOENT",
        "FileTooBig": "EFBIG",
        "InputOutput": "EIO",
        "InvalidId": "EINVAL",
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
    """Why a function failed. code is the error's name, errno is the closest
    errno, if there is one, and filename is what it failed on, or an invalid
    ID, if there is one."""

    code: ErrorCode
    left_behind: bool
    """Whether part of a snapshot remains, because it could not be removed, or
    deleting it stopped partway. Deleting it again removes the rest."""

    def __init__(self, code: ErrorCode, path: str | None = None, left_behind: bool = False):
        message = code + ("; part of the snapshot remains, which deleting it removes" if left_behind else "")
        if code in _ERRNOS:
            super().__init__(_ERRNOS[code], message, path)
        else:
            super().__init__(message)
            self.filename = path
        self.code = code
        self.left_behind = left_behind


@dataclass(frozen=True)
class Snapshot:
    """A snapshot: a directory named after its ID, such as feature.clonetree."""

    id: str
    path: str
    """It starts with the directory that the function was given."""


@dataclass(frozen=True)
class Created:
    """A snapshot that new created."""

    snapshot: Snapshot
    entries: int
    """How many files, directories and symlinks are in it."""
    size: int
    """The size of its files, in bytes."""
    added_size: int | None
    """How much less free space there is than before, if that is known. It is
    only an estimate, as it includes what everything else did meanwhile."""


@dataclass(frozen=True)
class Progress:
    """How far new is. Entries are files, directories and symlinks."""

    phase: Phase
    current: str
    """The name of the directory that is being cloned in one call or checked,
    or empty."""
    cloned: int
    """Entries cloned so far, except that those in directories cloned in one
    call are added as they are checked."""
    cloned_size: int
    """The size of the cloned files."""
    total: int | None
    """How many entries there are to clone, if that is known. new counts them
    first when it has a progress callback. The project can change after they
    are counted."""
    added_size: int | None
    """Once it is done, how much less free space there is, if that is known."""
    whole: bool
    """Whether directories may be cloned in one call, so that cloned does not
    increase steadily."""
    removed: int
    """Entries removed so far, if it failed or was canceled."""


@dataclass(frozen=True)
class SnapshotInfo:
    """A snapshot's sizes, so far or, once it is done, in full."""

    snapshot: Snapshot
    state: State
    size: int
    """The size of its files, in bytes, as copying them would take."""
    private_size: int | None
    """What only it uses, and so what deleting it would free, roughly. It does
    not include the filesystem's own data. It is None if it is not known, which
    it can become while measuring, or with size_only."""
    entries: int
    """Files, directories and others found in it."""
    elapsed: float
    """How long it has been measured for, or took, in seconds."""


@dataclass(frozen=True)
class UsageEntry:
    """A file or directory in a snapshot, and what only the snapshot uses in
    it."""

    path: str
    """Its path in the snapshot."""
    directory: bool
    """If so, its sizes include everything in it."""
    private_size: int
    missing_size: int | None
    """How much of it is in files that the project does not have at the same
    path. The rest is in files that differ from the project's. It is None if it
    is not known where the project is, as the snapshot is not in its clonetree
    directory."""


@dataclass(frozen=True)
class SnapshotUsage:
    """What a snapshot uses that nothing else does. Sizes are in bytes."""

    private_size: int
    """What deleting it would free, roughly. It does not include the
    filesystem's own data."""
    entries: builtins.list[UsageEntry]
    """The files and directories that use most of it, up to 10, with the largest
    first. None is in another, so what they do not add up to is elsewhere."""


@dataclass(frozen=True)
class CompactedEntry:
    """A file or directory in a snapshot."""

    path: str
    """Its path in the snapshot."""
    directory: bool
    """If so, its size includes everything in it."""
    size: int


@dataclass(frozen=True)
class CompactedSnapshot:
    """What compact did in a snapshot, or would do. Sizes are in bytes."""

    id: str
    files: int
    """How many files share the project's data that did not."""
    size: int
    """About how much space that frees. What several snapshots share is only in
    the first one's, as they free it together."""
    entries: builtins.list[CompactedEntry]
    """The files and directories that free most of it, up to 10, with the largest
    first. None is in another, so what they do not add up to is elsewhere."""


class Cancel:
    """Cancels new, info or delete while they run, from any thread. If it was
    canceled before one starts, that one raises Error with code "Canceled" at
    once."""

    def __init__(self) -> None:
        self._flag = ctypes.c_bool(False)

    def cancel(self) -> None:
        self._flag.value = True

    def is_canceled(self) -> bool:
        return self._flag.value


# The C types in clonetree/c.zig.


class _String(ctypes.Structure):
    _fields_ = [("ptr", ctypes.c_void_p), ("len", ctypes.c_size_t)]

    def str(self) -> str:
        return os.fsdecode(ctypes.string_at(self.ptr, self.len)) if self.len else ""


class _Snapshot(ctypes.Structure):
    _fields_ = [("id", _String), ("path", _String)]

    def snapshot(self) -> Snapshot:
        return Snapshot(id=self.id.str(), path=self.path.str())


class _Diagnostics(ctypes.Structure):
    _fields_ = [("path", ctypes.c_char * 4096), ("path_len", ctypes.c_size_t), ("left_behind", ctypes.c_bool)]


class _NewProgress(ctypes.Structure):
    _fields_ = [
        ("phase", ctypes.c_uint8),
        ("current", _String),
        ("cloned", ctypes.c_uint64),
        ("cloned_size", ctypes.c_uint64),
        ("total", ctypes.c_uint64),
        ("total_known", ctypes.c_bool),
        ("added_size", ctypes.c_uint64),
        ("added_size_known", ctypes.c_bool),
        ("whole", ctypes.c_bool),
        ("removed", ctypes.c_uint64),
    ]


class _Created(ctypes.Structure):
    _fields_ = [
        ("entries", ctypes.c_uint64),
        ("size", ctypes.c_uint64),
        ("added_size", ctypes.c_uint64),
        ("added_size_known", ctypes.c_bool),
    ]


class _Measured(ctypes.Structure):
    _fields_ = [
        ("snapshot", _Snapshot),
        ("state", ctypes.c_uint8),
        ("size", ctypes.c_uint64),
        ("private_size", ctypes.c_uint64),
        ("private_size_known", ctypes.c_bool),
        ("entries", ctypes.c_uint64),
        ("elapsed_ns", ctypes.c_uint64),
    ]


class _UsageEntry(ctypes.Structure):
    _fields_ = [
        ("path", _String),
        ("directory", ctypes.c_bool),
        ("private_size", ctypes.c_uint64),
        ("missing_size", ctypes.c_uint64),
        ("missing_size_known", ctypes.c_bool),
    ]


class _CompactedEntry(ctypes.Structure):
    _fields_ = [("path", _String), ("directory", ctypes.c_bool), ("size", ctypes.c_uint64)]


class _CompactedSnapshot(ctypes.Structure):
    _fields_ = [
        ("id", _String),
        ("files", ctypes.c_uint64),
        ("size", ctypes.c_uint64),
        ("entries", ctypes.POINTER(_CompactedEntry)),
        ("entries_len", ctypes.c_size_t),
    ]


_EachFn = ctypes.CFUNCTYPE(None, ctypes.POINTER(_Snapshot), ctypes.c_void_p)
_CompactFn = ctypes.CFUNCTYPE(None, ctypes.POINTER(_CompactedSnapshot), ctypes.c_void_p)
_UsageFn = ctypes.CFUNCTYPE(None, ctypes.POINTER(_UsageEntry), ctypes.c_void_p)
_NewFn = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.POINTER(_NewProgress), ctypes.c_void_p)
_InfoFn = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.POINTER(_Measured), ctypes.c_size_t, ctypes.c_bool, ctypes.c_void_p)
_DeleteFn = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_uint64, ctypes.c_void_p)
_CancelP = ctypes.POINTER(ctypes.c_bool)
_DiagnosticsP = ctypes.POINTER(_Diagnostics)

_PHASES: tuple[Phase, ...] = ("waiting", "counting", "cloning", "checking", "removing")
_STATES: tuple[State, ...] = ("waiting", "measuring", "done", "failed")


def _load() -> ctypes.CDLL | None:
    """The library: in the package, in a wheel for this platform, or in
    ../libs, where `zig build python` builds it in a clone of the repository.
    On Linux, the glibc build fails to load where there is only musl, so the
    musl build is tried next."""
    name = "libclonetree.dylib" if sys.platform == "darwin" else "libclonetree.so"
    here = os.path.dirname(os.path.abspath(__file__))
    paths = [os.path.join(here, name)]
    for tag in {"darwin": ["macosx"], "linux": ["manylinux", "musllinux"]}.get(sys.platform, []):
        paths += glob.glob(os.path.join(here, "..", "libs", f"{tag}_*_{platform.machine()}", name))
    for path in paths:
        try:
            lib = ctypes.CDLL(path)
        except OSError:
            continue
        c_char_p, c_int, c_void_p = ctypes.c_char_p, ctypes.c_int, ctypes.c_void_p
        signatures = {
            "clonetree_error_name": ([c_int], c_char_p),
            "clonetree_list": ([c_char_p, _EachFn, c_void_p, _DiagnosticsP], c_int),
            "clonetree_usage": (
                [c_char_p, c_char_p, _UsageFn, c_void_p, ctypes.POINTER(ctypes.c_uint64), _DiagnosticsP],
                c_int,
            ),
            "clonetree_compact": ([c_char_p, ctypes.c_bool, _CompactFn, c_void_p, _DiagnosticsP], c_int),
            "clonetree_new": (
                [c_char_p, c_char_p, c_char_p, _NewFn, c_void_p, _CancelP, ctypes.POINTER(_Created), _DiagnosticsP],
                c_int,
            ),
            "clonetree_info": ([c_char_p, ctypes.c_bool, _InfoFn, c_void_p, _CancelP, _DiagnosticsP], c_int),
            "clonetree_delete": ([c_char_p, c_char_p, _DeleteFn, c_void_p, _CancelP, _DiagnosticsP], c_int),
        }
        for function, (argtypes, restype) in signatures.items():
            getattr(lib, function).argtypes = argtypes
            getattr(lib, function).restype = restype
        return lib
    return None


_lib = _load()


def new(
    project: PathLike,
    id: str,
    *,
    dir: PathLike | None = None,
    progress: Callable[[Progress], object] | None = None,
    cancel: Cancel | None = None,
) -> Created:
    """Clones everything in project, except snapshots, to a new snapshot with
    this ID, in project's clonetree directory, unless dir says where. It creates
    that directory if necessary.

    It clones files, directories and symlinks, with their modes and
    modification times. A special file, such as a FIFO, makes it fail. If it
    fails, or is canceled, it removes the new snapshot before it raises. If
    that fails too, the error's left_behind is true, and deleting the snapshot
    removes the rest.

    progress is called about 20 times a second, and once more at the end, from
    the thread that called new. If it raises, new stops, and raises that.
    Without it, new does not count what there is to clone first, and does not
    notice Ctrl-C until it is done.
    """
    lib = _require()
    c_project, c_id = _path(project), _id(id)
    c_dir = _path(dir) if dir is not None else None

    def report(p: _NewProgress) -> None:
        assert progress is not None
        progress(
            Progress(
                phase=_PHASES[min(p.phase, len(_PHASES) - 1)],
                current=p.current.str(),
                cloned=p.cloned,
                cloned_size=p.cloned_size,
                total=p.total if p.total_known else None,
                added_size=p.added_size if p.added_size_known else None,
                whole=p.whole,
                removed=p.removed,
            )
        )

    callback = _Callback(lambda p, _: report(p.contents)) if progress else None
    created = _Created()
    d = _Diagnostics()
    code = lib.clonetree_new(
        c_project,
        c_id,
        c_dir,
        _NewFn(callback) if callback else _NewFn(),
        None,
        _cancel(cancel),
        ctypes.byref(created),
        ctypes.byref(d),
    )
    _check(code, d, callback)
    base = os.fsdecode(dir) if dir is not None else os.path.join(os.fsdecode(project), "clonetree")
    return Created(
        snapshot=Snapshot(id=id, path=os.path.join(base, f"{id}.clonetree")),
        entries=created.entries,
        size=created.size,
        added_size=created.added_size if created.added_size_known else None,
    )


def list(dir: PathLike) -> builtins.list[Snapshot]:
    """Returns the snapshots in dir or, if it has none, in its clonetree
    directory, in the order of their directories' names. A missing directory
    has none. It does not read the snapshots, so it is quick."""
    lib = _require()
    snapshots: builtins.list[Snapshot] = []
    each = _Callback(lambda s, _: snapshots.append(s.contents.snapshot()))
    d = _Diagnostics()
    code = lib.clonetree_list(_path(dir), _EachFn(each), None, ctypes.byref(d))
    _check(code, d, each)
    return snapshots


def info(
    dir: PathLike,
    *,
    size_only: bool = False,
    progress: Callable[[builtins.list[SnapshotInfo]], object] | None = None,
    cancel: Cancel | None = None,
) -> builtins.list[SnapshotInfo]:
    """Measures the snapshots that list returns, in that order. It mostly
    finishes them in order too. If measuring one fails, or it is canceled, it
    raises, and returns no snapshots. size_only leaves out private sizes, which
    is faster.

    progress is called about 20 times a second, once the snapshots are found,
    and once more at the end, from the thread that called info. If it raises,
    info stops, and raises that.
    """
    lib = _require()
    result: builtins.list[SnapshotInfo] = []

    def report(measured: ctypes._Pointer[_Measured], length: int, last: bool, _: object) -> None:
        nonlocal result
        infos = [_snapshot_info(measured[i]) for i in range(length)]
        if progress:
            progress(infos)
        if last:
            result = infos

    callback = _Callback(report)
    d = _Diagnostics()
    code = lib.clonetree_info(_path(dir), size_only, _InfoFn(callback), None, _cancel(cancel), ctypes.byref(d))
    _check(code, d, callback)
    return result


def usage(dir: PathLike, id: str) -> SnapshotUsage:
    """Finds what uses the most in the snapshot with this ID, which can be in dir
    or in its clonetree directory. It reads the whole snapshot, and does not
    notice Ctrl-C until it is done."""
    lib = _require()
    entries: builtins.list[UsageEntry] = []

    def add(entry: ctypes._Pointer[_UsageEntry], _: object) -> None:
        e = entry.contents
        missing_size = e.missing_size if e.missing_size_known else None
        entries.append(UsageEntry(e.path.str(), e.directory, e.private_size, missing_size))

    each = _Callback(add)
    private_size = ctypes.c_uint64()
    d = _Diagnostics()
    code = lib.clonetree_usage(
        _path(dir), _id(id), _UsageFn(each), None, ctypes.byref(private_size), ctypes.byref(d)
    )
    _check(code, d, each)
    return SnapshotUsage(private_size.value, entries)


def compact(dir: PathLike, *, dry_run: bool = False) -> builtins.list[CompactedSnapshot]:
    """Makes files in the snapshots in dir, or in its clonetree directory, share
    the project's data again, where they have come to be the same as the
    project's but use space of their own. Returns the snapshots that it did
    something in. With dry_run, it changes nothing, and returns what it would do.

    It compares all of each file's contents first, and leaves alone files under
    64 KiB and those that it cannot share without losing something, such as
    extended attributes. It raises Error with code "OperationUnsupported" if the
    snapshots are not in a project's clonetree directory.

    On macOS, it replaces files. So a program that has one open keeps the old
    one, and what it writes there is lost. If it fails, every file is as it was
    or shares the project's data, and calling it again does the rest. It does not
    notice Ctrl-C until it is done.
    """
    lib = _require()
    snapshots: builtins.list[CompactedSnapshot] = []

    def add(snapshot: ctypes._Pointer[_CompactedSnapshot], _: object) -> None:
        s = snapshot.contents
        entries = [CompactedEntry(e.path.str(), e.directory, e.size) for e in s.entries[: s.entries_len]]
        snapshots.append(CompactedSnapshot(s.id.str(), s.files, s.size, entries))

    each = _Callback(add)
    d = _Diagnostics()
    code = lib.clonetree_compact(_path(dir), dry_run, _CompactFn(each), None, ctypes.byref(d))
    _check(code, d, each)
    return snapshots


def delete(
    dir: PathLike,
    id: str,
    *,
    progress: Callable[[int], object] | None = None,
    cancel: Cancel | None = None,
) -> None:
    """Deletes the snapshot with this ID, and any changes in it. It can be in
    dir or in its clonetree directory.

    If it fails, or is canceled, it can have removed part of it. Deleting it
    again removes the rest.

    progress is called about 20 times a second, and once more at the end, from
    the thread that called delete, with how many files, directories and others
    it has removed. If it raises, delete stops, and raises that.
    """
    lib = _require()
    # Called even without progress, so that Ctrl-C can stop it.
    callback = _Callback(lambda removed, _: progress(removed) if progress else None)
    d = _Diagnostics()
    code = lib.clonetree_delete(_path(dir), _id(id), _DeleteFn(callback), None, _cancel(cancel), ctypes.byref(d))
    _check(code, d, callback)


class _Callback:
    """A function that C calls back. An exception cannot pass through C, so it
    keeps the exception, and returns false, which cancels the operation. _check
    raises it once the C function has returned."""

    def __init__(self, f: Callable[..., object]):
        self.f = f
        self.error: BaseException | None = None

    def __call__(self, *args: object) -> bool:
        if self.error is not None:
            return False
        try:
            self.f(*args)
            return True
        # BaseException too, so that Ctrl-C cancels the operation, and is raised once it stops.
        except BaseException as err:  # noqa: BLE001
            self.error = err
            return False


def _require() -> ctypes.CDLL:
    if _lib is None:
        raise Error("OperationUnsupported")
    return _lib


def _path(path: PathLike) -> bytes:
    encoded = os.fsencode(path)
    if b"\0" in encoded:
        raise Error("BadPathName")
    return encoded


def _id(id: str) -> bytes:
    if not isinstance(id, str):
        raise TypeError("id must be a str")
    if "\0" in id:
        raise Error("InvalidId", id)
    return id.encode()


def _cancel(cancel: Cancel | None) -> ctypes._Pointer[ctypes.c_bool] | None:
    return ctypes.pointer(cancel._flag) if cancel is not None else None


def _check(code: int, d: _Diagnostics, callback: _Callback | None) -> None:
    """Raises what callback raised, or the error for code."""
    if callback is not None and callback.error is not None:
        raise callback.error
    if code == 0:
        return
    name = _lib.clonetree_error_name(code) if _lib else None
    path = os.fsdecode(d.path[: d.path_len]) if d.path_len else None
    raise Error(name.decode() if name else "Unexpected", path, d.left_behind)


def _snapshot_info(m: _Measured) -> SnapshotInfo:
    return SnapshotInfo(
        snapshot=m.snapshot.snapshot(),
        state=_STATES[min(m.state, len(_STATES) - 1)],
        size=m.size,
        private_size=m.private_size if m.private_size_known else None,
        entries=m.entries,
        elapsed=m.elapsed_ns / 1e9,
    )


def _error_names() -> builtins.list[str]:
    """The names of every error the library has, for the tests."""
    names: builtins.list[str] = []
    while _lib is not None and (name := _lib.clonetree_error_name(len(names) + 1)):
        names.append(name.decode())
    return names
