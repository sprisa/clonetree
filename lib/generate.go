//go:build generate

// Package lib builds the Zig libraries for their Go packages. Run go generate
// in this directory, where build.zig is, after changing any Zig code, and
// commit what it writes. It needs Zig 0.17, and zigo's source in ../../zigo, as
// in the monorepo.
package lib

// TODO: Before releasing these, use a released version of zigo instead, and
// check in CI that generating them again changes nothing.
//go:generate env GOWORK=off go build -C ../../zigo -o ../clonetree/lib/.zig-cache/zigo .
//go:generate -command zigo ./.zig-cache/zigo
//go:generate zigo clonefile/go.zig clonetree/go.zig
