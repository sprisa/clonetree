//! libclonetree's C functions, from its c.zig, and the functions that call them.

use crate::*;
use std::{
    any::Any,
    ffi::{CStr, CString, OsStr, c_char, c_int, c_void},
    os::unix::ffi::OsStrExt,
    panic::{self, AssertUnwindSafe},
    ptr, slice,
    sync::atomic::AtomicBool,
};

#[repr(C)]
struct Str {
    ptr: *const u8,
    len: usize,
}

#[repr(C)]
struct CSnapshot {
    id: Str,
    path: Str,
}

#[repr(C)]
struct Diagnostics {
    path: [u8; 4096],
    path_len: usize,
    left_behind: bool,
}

#[repr(C)]
struct NewProgress {
    phase: u8,
    current: Str,
    cloned: u64,
    cloned_size: u64,
    total: u64,
    total_known: bool,
    added_size: u64,
    added_size_known: bool,
    whole: bool,
    removed: u64,
}

#[repr(C)]
#[derive(Default)]
struct CCreated {
    entries: u64,
    size: u64,
    added_size: u64,
    added_size_known: bool,
}

#[repr(C)]
struct Measured {
    snapshot: CSnapshot,
    state: u8,
    size: u64,
    private_size: u64,
    private_size_known: bool,
    entries: u64,
    elapsed_ns: u64,
}

#[repr(C)]
struct CUsageEntry {
    path: Str,
    directory: bool,
    private_size: u64,
    missing_size: u64,
    missing_size_known: bool,
}

#[repr(C)]
struct CCompactedEntry {
    path: Str,
    directory: bool,
    size: u64,
}

#[repr(C)]
struct CCompactedSnapshot {
    id: Str,
    files: u64,
    size: u64,
    entries: *const CCompactedEntry,
    entries_len: usize,
}

type Context = *mut c_void;

unsafe extern "C" {
    fn clonetree_error_name(code: c_int) -> *const c_char;
    fn clonetree_list(
        dir: *const c_char,
        each: extern "C" fn(*const CSnapshot, Context),
        context: Context,
        diagnostics: *mut Diagnostics,
    ) -> c_int;
    fn clonetree_usage(
        dir: *const c_char,
        id: *const c_char,
        each: extern "C" fn(*const CUsageEntry, Context),
        context: Context,
        private_size: *mut u64,
        diagnostics: *mut Diagnostics,
    ) -> c_int;
    fn clonetree_compact(
        dir: *const c_char,
        dry_run: bool,
        each: extern "C" fn(*const CCompactedSnapshot, Context),
        context: Context,
        diagnostics: *mut Diagnostics,
    ) -> c_int;
    fn clonetree_new(
        project: *const c_char,
        id: *const c_char,
        dir: *const c_char,
        progress: Option<extern "C" fn(*const NewProgress, Context) -> bool>,
        context: Context,
        cancel: *const AtomicBool,
        created: *mut CCreated,
        diagnostics: *mut Diagnostics,
    ) -> c_int;
    fn clonetree_info(
        dir: *const c_char,
        size_only: bool,
        report: extern "C" fn(*const Measured, usize, bool, Context) -> bool,
        context: Context,
        cancel: *const AtomicBool,
        diagnostics: *mut Diagnostics,
    ) -> c_int;
    fn clonetree_delete(
        dir: *const c_char,
        id: *const c_char,
        progress: Option<extern "C" fn(u64, Context) -> bool>,
        context: Context,
        cancel: *const AtomicBool,
        diagnostics: *mut Diagnostics,
    ) -> c_int;
}

pub fn list(dir: &Path) -> Result<Vec<Snapshot>, Error> {
    extern "C" fn each(s: *const CSnapshot, context: Context) {
        let snapshots = unsafe { &mut *(context as *mut Vec<Snapshot>) };
        snapshots.push(snapshot(unsafe { &*s }));
    }
    let dir = c_path(dir)?;
    let mut snapshots = Vec::new();
    let mut d = diagnostics();
    let code = unsafe {
        clonetree_list(
            dir.as_ptr(),
            each,
            &mut snapshots as *mut _ as Context,
            &mut d,
        )
    };
    check(code, &d)?;
    Ok(snapshots)
}

pub fn usage(dir: &Path, id: &str) -> Result<SnapshotUsage, Error> {
    extern "C" fn each(e: *const CUsageEntry, context: Context) {
        let entries = unsafe { &mut *(context as *mut Vec<UsageEntry>) };
        let e = unsafe { &*e };
        entries.push(UsageEntry {
            path: PathBuf::from(OsStr::from_bytes(bytes(&e.path))),
            directory: e.directory,
            private_size: e.private_size,
            missing_size: e.missing_size_known.then_some(e.missing_size),
        });
    }
    let (dir, id) = (c_path(dir)?, c_string(id)?);
    let mut usage = SnapshotUsage::default();
    let mut d = diagnostics();
    let code = unsafe {
        clonetree_usage(
            dir.as_ptr(),
            id.as_ptr(),
            each,
            &mut usage.entries as *mut _ as Context,
            &mut usage.private_size,
            &mut d,
        )
    };
    check(code, &d)?;
    Ok(usage)
}

pub fn compact(dir: &Path, dry_run: bool) -> Result<Vec<CompactedSnapshot>, Error> {
    extern "C" fn each(s: *const CCompactedSnapshot, context: Context) {
        let snapshots = unsafe { &mut *(context as *mut Vec<CompactedSnapshot>) };
        let s = unsafe { &*s };
        let entries = unsafe { slice::from_raw_parts(s.entries, s.entries_len) };
        snapshots.push(CompactedSnapshot {
            id: String::from_utf8_lossy(bytes(&s.id)).into_owned(),
            files: s.files,
            size: s.size,
            entries: entries
                .iter()
                .map(|e| CompactedEntry {
                    path: PathBuf::from(OsStr::from_bytes(bytes(&e.path))),
                    directory: e.directory,
                    size: e.size,
                })
                .collect(),
        });
    }
    let dir = c_path(dir)?;
    let mut snapshots = Vec::new();
    let mut d = diagnostics();
    let context = &mut snapshots as *mut _ as Context;
    let code = unsafe { clonetree_compact(dir.as_ptr(), dry_run, each, context, &mut d) };
    check(code, &d)?;
    Ok(snapshots)
}

pub fn new(project: &Path, id: &str, options: NewOptions) -> Result<Created, Error> {
    extern "C" fn report(p: *const NewProgress, context: Context) -> bool {
        let callback = unsafe { &mut *(context as *mut Callback<&mut dyn FnMut(&Progress)>) };
        let p = progress(unsafe { &*p });
        callback.call(|f| f(&p))
    }
    let NewOptions {
        dir,
        progress: f,
        cancel,
    } = options;
    let (c_project, c_id) = (c_path(project)?, c_string(id)?);
    let c_dir = dir.map(c_path).transpose()?;
    let mut callback = f.map(Callback::new);
    let mut created = CCreated::default();
    let mut d = diagnostics();
    let code = unsafe {
        clonetree_new(
            c_project.as_ptr(),
            c_id.as_ptr(),
            c_dir.as_ref().map_or(ptr::null(), |d| d.as_ptr()),
            callback.as_ref().map(|_| report as _),
            context(&mut callback),
            cancel_ptr(cancel),
            &mut created,
            &mut d,
        )
    };
    callback.map(Callback::finish);
    check(code, &d)?;
    let dir = dir.map_or_else(|| project.join("clonetree"), Path::to_path_buf);
    Ok(Created {
        snapshot: Snapshot {
            id: id.to_string(),
            path: dir.join(format!("{id}.clonetree")),
        },
        entries: created.entries,
        size: created.size,
        added_size: created.added_size_known.then_some(created.added_size),
    })
}

pub fn info(dir: &Path, options: InfoOptions) -> Result<Vec<SnapshotInfo>, Error> {
    struct Infos<'a> {
        #[allow(clippy::type_complexity)]
        progress: Option<&'a mut dyn FnMut(&[SnapshotInfo])>,
        last: Vec<SnapshotInfo>,
    }
    extern "C" fn report(
        measured: *const Measured,
        len: usize,
        last: bool,
        context: Context,
    ) -> bool {
        let callback = unsafe { &mut *(context as *mut Callback<Infos>) };
        let measured = if len == 0 {
            &[][..]
        } else {
            unsafe { slice::from_raw_parts(measured, len) }
        };
        let infos: Vec<_> = measured.iter().map(snapshot_info).collect();
        callback.call(|state| {
            if let Some(f) = &mut state.progress {
                f(&infos);
            }
            if last {
                state.last = infos;
            }
        })
    }
    let InfoOptions {
        size_only,
        progress: f,
        cancel,
    } = options;
    let dir = c_path(dir)?;
    let mut callback = Some(Callback::new(Infos {
        progress: f,
        last: Vec::new(),
    }));
    let mut d = diagnostics();
    let code = unsafe {
        clonetree_info(
            dir.as_ptr(),
            size_only,
            report,
            context(&mut callback),
            cancel_ptr(cancel),
            &mut d,
        )
    };
    let infos = callback.map(Callback::finish).map(|state| state.last);
    check(code, &d)?;
    Ok(infos.unwrap_or_default())
}

pub fn delete(dir: &Path, id: &str, options: DeleteOptions) -> Result<(), Error> {
    extern "C" fn report(removed: u64, context: Context) -> bool {
        let callback = unsafe { &mut *(context as *mut Callback<&mut dyn FnMut(u64)>) };
        callback.call(|f| f(removed))
    }
    let DeleteOptions {
        progress: f,
        cancel,
    } = options;
    let (c_dir, c_id) = (c_path(dir)?, c_string(id)?);
    let mut callback = f.map(Callback::new);
    let mut d = diagnostics();
    let code = unsafe {
        clonetree_delete(
            c_dir.as_ptr(),
            c_id.as_ptr(),
            callback.as_ref().map(|_| report as _),
            context(&mut callback),
            cancel_ptr(cancel),
            &mut d,
        )
    };
    callback.map(Callback::finish);
    check(code, &d)
}

/// A closure that C calls back. A panic in it cannot unwind through C, so it
/// keeps the panic, and returns false, which cancels the operation. finish
/// resumes the panic once the C function has returned.
struct Callback<F> {
    f: F,
    panic: Option<Box<dyn Any + Send>>,
}

impl<F> Callback<F> {
    fn new(f: F) -> Callback<F> {
        Callback { f, panic: None }
    }

    /// Calls call with f, unless it panicked before, and returns whether to go on.
    fn call(&mut self, call: impl FnOnce(&mut F)) -> bool {
        if self.panic.is_some() {
            return false;
        }
        match panic::catch_unwind(AssertUnwindSafe(|| call(&mut self.f))) {
            Ok(()) => true,
            Err(panic) => {
                self.panic = Some(panic);
                false
            }
        }
    }

    fn finish(self) -> F {
        if let Some(panic) = self.panic {
            panic::resume_unwind(panic);
        }
        self.f
    }
}

fn context<F>(callback: &mut Option<Callback<F>>) -> Context {
    callback
        .as_mut()
        .map_or(ptr::null_mut(), |c| c as *mut _ as Context)
}

fn cancel_ptr(cancel: Option<&Cancel>) -> *const AtomicBool {
    cancel.map_or(ptr::null(), |c| &*c.0)
}

fn diagnostics() -> Diagnostics {
    Diagnostics {
        path: [0; 4096],
        path_len: 0,
        left_behind: false,
    }
}

fn check(code: c_int, d: &Diagnostics) -> Result<(), Error> {
    if code == 0 {
        return Ok(());
    }
    let kind = error_name(code)
        .and_then(ErrorKind::named)
        .unwrap_or(ErrorKind::Unexpected);
    let path = &d.path[..d.path_len];
    Err(Error {
        kind,
        path: (!path.is_empty()).then(|| PathBuf::from(OsStr::from_bytes(path))),
        left_behind: d.left_behind,
    })
}

fn progress(p: &NewProgress) -> Progress {
    Progress {
        phase: match p.phase {
            0 => Phase::Waiting,
            1 => Phase::Counting,
            2 => Phase::Cloning,
            3 => Phase::Checking,
            _ => Phase::Removing,
        },
        current: String::from_utf8_lossy(bytes(&p.current)).into_owned(),
        cloned: p.cloned,
        cloned_size: p.cloned_size,
        total: p.total_known.then_some(p.total),
        added_size: p.added_size_known.then_some(p.added_size),
        whole: p.whole,
        removed: p.removed,
    }
}

fn snapshot_info(m: &Measured) -> SnapshotInfo {
    SnapshotInfo {
        snapshot: snapshot(&m.snapshot),
        state: match m.state {
            0 => State::Waiting,
            1 => State::Measuring,
            2 => State::Done,
            _ => State::Failed,
        },
        size: m.size,
        private_size: m.private_size_known.then_some(m.private_size),
        entries: m.entries,
        elapsed: Duration::from_nanos(m.elapsed_ns),
    }
}

fn snapshot(s: &CSnapshot) -> Snapshot {
    Snapshot {
        id: String::from_utf8_lossy(bytes(&s.id)).into_owned(),
        path: PathBuf::from(OsStr::from_bytes(bytes(&s.path))),
    }
}

fn bytes(s: &Str) -> &[u8] {
    if s.len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(s.ptr, s.len) }
    }
}

fn c_path(path: &Path) -> Result<CString, Error> {
    CString::new(path.as_os_str().as_bytes()).map_err(|_| ErrorKind::BadPathName.into())
}

fn c_string(s: &str) -> Result<CString, Error> {
    CString::new(s).map_err(|_| ErrorKind::InvalidId.into())
}

pub(crate) fn error_name(code: c_int) -> Option<&'static str> {
    let name = unsafe { clonetree_error_name(code) };
    if name.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(name) }.to_str().ok()
}
