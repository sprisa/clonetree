//go:build !((darwin || linux) && (amd64 || arm64))

package clonetree

import (
	"errors"
	"testing"
)

func TestUnsupported(t *testing.T) {
	_, newErr := New(t.Context(), "project", "x", nil, nil)
	_, listErr := List("project", nil)
	_, infoErr := Info(t.Context(), "project", nil, nil)
	_, usageErr := Usage(t.Context(), "project", "x", nil)
	_, compactErr := Compact(t.Context(), "project", CompactOptions{}, nil)
	for _, err := range []error{newErr, listErr, infoErr, usageErr, compactErr, Delete(t.Context(), "project", "x", nil, nil)} {
		if !errors.Is(err, errors.ErrUnsupported) {
			t.Error(err)
		}
	}
}
