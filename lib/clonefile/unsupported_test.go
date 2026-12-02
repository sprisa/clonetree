//go:build !((darwin || linux) && (amd64 || arm64))

package clonefile

import (
	"errors"
	"testing"
)

func TestUnsupported(t *testing.T) {
	if err := Clone("src", "dst"); !errors.Is(err, errors.ErrUnsupported) {
		t.Error(err)
	}
}
