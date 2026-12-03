/**
 * Clones `src`, a regular file or a directory with everything in it, to `dst`.
 * The clone shares the original's data on disk, so only data that changes
 * later in either copy takes new space.
 *
 * It:
 * - never falls back to copying data;
 * - never replaces anything: `dst` must not exist, but its parent must;
 * - does not follow a symlink at the end of `src`, or clone the link itself;
 * - removes what it created if it fails, if it can;
 * - runs on a thread of its own, so it does not block the event loop.
 *
 * Clones keep permissions, except that regular files lose set-user-ID and
 * set-group-ID. Regular files also keep their modification times. Directories
 * do on Linux, but not always on macOS. macOS also keeps extended attributes
 * and file flags, and Linux does not. Hard links become separate files.
 *
 * macOS clones a whole directory in one system call. Linux clones each file in
 * turn, and fails if it finds anything other than regular files, directories
 * and symlinks.
 *
 * @throws {ClonefileError} If it fails, the promise rejects with one.
 */
export function clone(src: string, dst: string): Promise<void>

/** What {@link clone} rejects with. Its message is its code. */
export interface ClonefileError extends Error {
  code: ErrorCode
}

/** Why {@link clone} failed. The names are those of Zig's standard library. */
export type ErrorCode =
  | 'AccessDenied'
  | 'BadPathName'
  /** The source and destination are on different filesystems. */
  | 'CrossDevice'
  /** Cloning a directory into itself would never end. */
  | 'DestinationInsideSource'
  | 'DeviceBusy'
  | 'DirNotEmpty'
  | 'DiskQuota'
  | 'FileBusy'
  | 'FileNotFound'
  | 'FileTooBig'
  | 'InputOutput'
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
  /**
   * The source is not a regular file or a directory, or has something in it
   * that is not one of those or a symlink.
   */
  | 'UnsupportedFileType'
