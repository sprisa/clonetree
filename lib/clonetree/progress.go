package clonetree

import (
	"context"
	"time"
	"unsafe"
)

// pointer is for pointers to Zig's memory, which zigo returns as integers.
func pointer(ptr uintptr) unsafe.Pointer { return *(*unsafe.Pointer)(unsafe.Pointer(&ptr)) }

// clearDiagnostics clears d, unless it is nil, as Zig would.
func clearDiagnostics(d *Diagnostics) {
	if d != nil {
		*d = Diagnostics{}
	}
}

// progressInterval is how often functions report progress. Tests change it.
var progressInterval = 50 * time.Millisecond

// withProgress returns what f does. If report is not nil, it calls it now and
// then while f runs on another goroutine, and once more, with last set, once f
// has returned. If report panics, it cancels f and waits for it. If f panics,
// so does this.
func withProgress(ctx context.Context, f func(context.Context) error, report func(last bool)) error {
	if err := ctx.Err(); err != nil {
		return err // zigo would not call Zig.
	}
	if report == nil {
		return f(ctx)
	}
	ctx, cancel := context.WithCancel(ctx)
	var err error
	var panicked any
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer func() { panicked = recover() }()
		err = f(ctx)
	}()
	defer func() {
		cancel()
		<-done
	}()
	ticker := time.NewTicker(progressInterval)
	defer ticker.Stop()
	for {
		select {
		case <-done:
			if panicked != nil {
				panic(panicked)
			}
			report(true)
			return err
		case <-ticker.C:
			report(false)
		}
	}
}
