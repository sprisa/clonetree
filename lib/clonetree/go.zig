//! What the Go package gets. Names that start with an underscore are private
//! in Go, for the package's own code, which uses the operations to report
//! progress while they run.

const clonetree = @import("clonetree.zig");
const Creator = clonetree.Creator;
const Measurer = clonetree.Measurer;
const Remover = clonetree.Remover;

// Both are called Options where they are declared.
pub const _CreateOptions = clonetree.CreateOptions;
pub const _MeasureOptions = clonetree.MeasureOptions;

pub const list = clonetree.list;
pub const usage = clonetree.usage;
pub const compact = clonetree.compact;
pub const CompactOptions = clonetree.CompactOptions;

pub const _creatorCreate = Creator.create;
pub const _creatorClone = Creator.clone;
pub const _creatorProgress = Creator.progress;
pub const _creatorDestroy = Creator.destroy;

pub const _measurerCreate = Measurer.create;
pub const _measurerMeasure = Measurer.measure;
pub const _measurerFound = Measurer.found;
pub const _measurerMeasured = Measurer.measured;
pub const _measurerDestroy = Measurer.destroy;

pub const _removerCreate = Remover.create;
pub const _removerDelete = Remover.delete;
pub const _removerProgress = Remover.progress;
pub const _removerDestroy = Remover.destroy;
