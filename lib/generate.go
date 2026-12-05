//go:build generate

// Package lib builds the Zig libraries for their Go packages. Run go generate
// in this directory, where build.zig is, after changing any Zig code, and
// commit what it writes. It needs Zig 0.17, and runs the newest zigo.
package lib

//go:generate go run github.com/sprisa/zigo@latest clonefile/go.zig clonetree/go.zig
