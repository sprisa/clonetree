/**
 * Clones everything in `project`, except snapshots, to a new snapshot with this
 * ID, in `project`'s clonetree directory, unless `options.dir` says where. It
 * creates that directory if necessary.
 *
 * It clones files, directories and symlinks, with their modes and
 * modification times. A special file, such as a FIFO, makes it fail. If it
 * fails, or is canceled, it removes the new snapshot before the promise
 * rejects. If that fails too, the error's `leftBehind` is true, and deleting
 * the snapshot removes the rest.
 *
 * @throws {ClonetreeError} If it fails, the promise rejects with one.
 */
declare function newSnapshot(project: string, id: string, options?: NewOptions): Promise<Created>

/**
 * Returns the snapshots in `dir` or, if it has none, in its clonetree
 * directory, in the order of their directories' names. A missing directory has
 * none. It does not read the snapshots, so it is quick.
 *
 * @throws {ClonetreeError} If it fails, the promise rejects with one.
 */
export function list(dir: string): Promise<Snapshot[]>

/**
 * Measures the snapshots that {@link list} returns, in that order. It mostly
 * finishes them in order too. If measuring one fails, or it is canceled, the
 * promise rejects.
 *
 * @throws {ClonetreeError} If it fails, the promise rejects with one.
 */
export function info(dir: string, options?: InfoOptions): Promise<SnapshotInfo[]>

/**
 * Finds what uses the most in the snapshot with this ID, which can be in `dir`
 * or in its clonetree directory. It reads the whole snapshot.
 *
 * @throws {ClonetreeError} If it fails, the promise rejects with one.
 */
export function usage(dir: string, id: string): Promise<SnapshotUsage>

/**
 * Makes files in the snapshots in `dir`, or in its clonetree directory, share
 * the project's data again, where they have come to be the same as the
 * project's but use space of their own. Returns the snapshots that it did
 * something in.
 *
 * It compares all of each file's contents first, and leaves alone files under
 * 64 KiB and those that it cannot share without losing something, such as
 * extended attributes. It rejects with `'OperationUnsupported'` if the snapshots
 * are not in a project's clonetree directory.
 *
 * On macOS, it replaces files. So a program that has one open keeps the old one,
 * and what it writes there is lost. If it fails, every file is as it was or
 * shares the project's data, and calling it again does the rest.
 *
 * @throws {ClonetreeError} If it fails, the promise rejects with one.
 */
export function compact(dir: string, options?: CompactOptions): Promise<CompactedSnapshot[]>

/**
 * Deletes the snapshot with this ID, and any changes in it. It can be in `dir`
 * or in its clonetree directory.
 *
 * If it fails, or is canceled, it can have removed part of it. Deleting it
 * again removes the rest.
 *
 * @throws {ClonetreeError} If it fails, the promise rejects with one.
 */
declare function deleteSnapshot(dir: string, id: string, options?: DeleteOptions): Promise<void>

export { newSnapshot as new, deleteSnapshot as delete }

/** A snapshot: a directory named after its ID, such as `feature.clonetree`. */
export interface Snapshot {
  id: string
  /** It starts with the directory that the function was given. */
  path: string
}

/**
 * The options that the functions which run for a while share. They run on
 * threads of their own, so they do not block the event loop.
 */
interface Options<P> {
  /**
   * Called about 20 times a second, and once more at the end. If it throws, the
   * operation stops, and the promise rejects with what it threw.
   */
  onProgress?: (progress: P) => void
  /** Cancels the operation, which then rejects with code `'Canceled'`. */
  signal?: AbortSignal
}

/** Options for {@link newSnapshot `new`}. */
export interface NewOptions extends Options<Progress> {
  /**
   * The directory to create the snapshot in, if not the project's clonetree
   * directory.
   */
  dir?: string
}

/** A snapshot that {@link newSnapshot `new`} created. */
export interface Created {
  snapshot: Snapshot
  /** How many files, directories and symlinks are in it. */
  entries: number
  /** The size of its files, in bytes. */
  size: number
  /**
   * How much less free space there is than before, if that is known. It is only
   * an estimate, as it includes what everything else did meanwhile.
   */
  addedSize: number | null
}

/** How far {@link newSnapshot `new`} is. Entries are files, directories and symlinks. */
export interface Progress {
  phase: Phase
  /** The name of the directory that is being cloned in one call or checked, or empty. */
  current: string
  /**
   * Entries cloned so far, except that those in directories cloned in one call
   * are added as they are checked.
   */
  cloned: number
  /** The size of the cloned files. */
  clonedSize: number
  /**
   * How many entries there are to clone, if that is known. It counts them first
   * when there is an `onProgress`. The project can change after they are
   * counted.
   */
  total: number | null
  /** Once it is done, how much less free space there is, if that is known. */
  addedSize: number | null
  /**
   * Whether directories may be cloned in one call, so that `cloned` does not
   * increase steadily.
   */
  whole: boolean
  /** Entries removed so far, if it failed or was canceled. */
  removed: number
}

/**
 * What {@link newSnapshot `new`} is doing: `'counting'` what there is to clone,
 * `'checking'` a directory that was cloned in one call, or `'removing'` the
 * snapshot, as it failed or was canceled.
 */
export type Phase = 'waiting' | 'counting' | 'cloning' | 'checking' | 'removing'

/** Options for {@link info}. */
export interface InfoOptions extends Options<SnapshotInfo[]> {
  /** Leaves out private sizes, which is faster. */
  sizeOnly?: boolean
}

/** A snapshot's sizes, so far or, once it is done, in full. */
export interface SnapshotInfo {
  snapshot: Snapshot
  state: State
  /** The size of its files, in bytes, as copying them would take. */
  size: number
  /**
   * What only it uses, and so what deleting it would free, roughly. It does not
   * include the filesystem's own data. It is null if it is not known, which it
   * can become while measuring, or with `sizeOnly`.
   */
  privateSize: number | null
  /** Files, directories and others found in it. */
  entries: number
  /** How long it has been measured for, or took, in milliseconds. */
  elapsedMs: number
}

/** What a snapshot uses that nothing else does. Sizes are in bytes. */
export interface SnapshotUsage {
  /**
   * What deleting it would free, roughly. It does not include the filesystem's
   * own data.
   */
  privateSize: number
  /**
   * The files and directories that use most of it, up to 10, with the largest
   * first. None is in another, so what they do not add up to is elsewhere.
   */
  entries: UsageEntry[]
}

/** A file or directory in a snapshot, and what only the snapshot uses in it. */
export interface UsageEntry {
  /** Its path in the snapshot. */
  path: string
  /** If so, its sizes include everything in it. */
  directory: boolean
  privateSize: number
  /**
   * How much of it is in files that the project does not have at the same path.
   * The rest is in files that differ from the project's. It is null if it is not
   * known where the project is, as the snapshot is not in its clonetree
   * directory.
   */
  missingSize: number | null
}

/** Options for {@link compact}. */
export interface CompactOptions {
  /** Changes nothing, and returns what it would do. */
  dryRun?: boolean
}

/** What {@link compact} did in a snapshot, or would do. Sizes are in bytes. */
export interface CompactedSnapshot {
  id: string
  /** How many files share the project's data that did not. */
  files: number
  /**
   * About how much space that frees. What several snapshots share is only in the
   * first one's, as they free it together.
   */
  size: number
  /**
   * The files and directories that free most of it, up to 10, with the largest
   * first. None is in another, so what they do not add up to is elsewhere.
   */
  entries: CompactedEntry[]
}

/** A file or directory in a snapshot. */
export interface CompactedEntry {
  /** Its path in the snapshot. */
  path: string
  /** If so, its size includes everything in it. */
  directory: boolean
  size: number
}

/** How far measuring a snapshot is. */
export type State = 'waiting' | 'measuring' | 'done' | 'failed'

/**
 * Options for {@link deleteSnapshot `delete`}. Its progress is how many files,
 * directories and others it has removed.
 */
export interface DeleteOptions extends Options<number> {}

/**
 * What the functions reject with. Its message has its path and code, such as
 * `'feature: InvalidId'`.
 */
export interface ClonetreeError extends Error {
  code: ErrorCode
  /** What it failed on, or an invalid ID, if there is one. */
  path?: string
  /**
   * Whether part of a snapshot remains, because it could not be removed, or
   * deleting it stopped partway. Deleting it again removes the rest.
   */
  leftBehind: boolean
}

/** Why a function failed. The names are those of Zig's standard library. */
export type ErrorCode =
  | 'AccessDenied'
  | 'BadPathName'
  | 'Canceled'
  /** A snapshot has to be on the project's filesystem. */
  | 'CrossDevice'
  | 'DeviceBusy'
  | 'DirNotEmpty'
  | 'DiskQuota'
  | 'FileBusy'
  | 'FileNotFound'
  | 'FileTooBig'
  | 'InputOutput'
  /**
   * An ID must start with an ASCII letter or digit, and can only have those,
   * hyphens and underscores, up to 245 of them.
   */
  | 'InvalidId'
  | 'IsDir'
  | 'LinkQuotaExceeded'
  | 'NameTooLong'
  | 'NoDevice'
  | 'NoSpaceLeft'
  | 'NotDir'
  /** The filesystem cannot clone, or there is no addon for this platform. */
  | 'OperationUnsupported'
  | 'OutOfMemory'
  | 'PathAlreadyExists'
  | 'PermissionDenied'
  | 'ProcessFdQuotaExceeded'
  | 'ReadOnlyFileSystem'
  | 'SymLinkLoop'
  | 'SystemFdQuotaExceeded'
  | 'SystemResources'
  | 'Unexpected'
  /** Something in the project is not a regular file, a directory or a symlink. */
  | 'UnsupportedFileType'
