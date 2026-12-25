//! Where there is no libclonetree for the target, every function fails.

use crate::*;

fn unsupported<T>() -> Result<T, Error> {
    Err(ErrorKind::OperationUnsupported.into())
}

pub fn new(_: &Path, _: &str, _: NewOptions) -> Result<Created, Error> {
    unsupported()
}

pub fn list(_: &Path) -> Result<Vec<Snapshot>, Error> {
    unsupported()
}

pub fn info(_: &Path, _: InfoOptions) -> Result<Vec<SnapshotInfo>, Error> {
    unsupported()
}

pub fn usage(_: &Path, _: &str) -> Result<SnapshotUsage, Error> {
    unsupported()
}

pub fn compact(_: &Path, _: bool) -> Result<Vec<CompactedSnapshot>, Error> {
    unsupported()
}

pub fn delete(_: &Path, _: &str, _: DeleteOptions) -> Result<(), Error> {
    unsupported()
}
