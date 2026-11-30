// Package clonefile clones files and directories with copy-on-write. A clone
// shares its data with the original until either changes, so it takes little
// time and space.
//
// It needs a filesystem that can do so, such as APFS on macOS, or XFS or Btrfs
// on Linux. It supports both on amd64 and arm64, without cgo. Elsewhere, Clone
// returns an error that is [errors.ErrUnsupported].
//
// On macOS, a notarized program that uses this needs an entitlement:
// com.apple.security.cs.allow-unsigned-executable-memory. Without it, macOS on
// Apple silicon stops the program when it first calls this, with no error.
//
// All of the rest is generated from go.zig. See generate.go in the directory
// above.
package clonefile
