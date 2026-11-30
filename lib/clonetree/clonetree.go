// Package clonetree creates and manages copy-on-write snapshots of a project.
// They share their data with the project until either changes, so they take
// little time and space.
//
// A snapshot is a directory named after its ID, such as feature.clonetree. They
// are usually in the project's clonetree directory. Functions that take the
// directory that snapshots are in can be given the project instead.
//
// It needs a filesystem that can clone files, such as APFS on macOS, or XFS or
// Btrfs on Linux. It supports both on amd64 and arm64, without cgo. Elsewhere,
// functions return an error that is [errors.ErrUnsupported].
//
// On macOS, a notarized program that uses this needs an entitlement:
// com.apple.security.cs.allow-unsigned-executable-memory. Without it, macOS on
// Apple silicon stops the program when it first calls this, with no error.
//
// Use [New], [List], [Info] and [Delete]. [errors.Is] finds this package's
// errors, such as [ErrInvalidId], and some of Go's, such as [io/fs.ErrExist].
// If the context is done, they return its error, except for List, which has
// none. For more about an error, such as the path that failed, give them a
// [Diagnostics], or nil. Each call replaces what it has.
//
// [List], the errors and most types are generated from Zig, with private
// functions that New, Info and Delete use. See generate.go in the directory
// above.
package clonetree
