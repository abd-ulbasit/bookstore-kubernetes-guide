package books

import (
	"slices"
	"testing"
)

func TestEnginesFindTheSameBook(t *testing.T) {
	for _, e := range []Engine{Old, New} {
		got, err := e.Find("kubernetes patterns")
		if err != nil || !slices.Contains(got, "Kubernetes Patterns") {
			t.Errorf("%s: got %v, %v", e.Name(), got, err)
		}
	}
}

// The deliberate fault of the lab: only the new engine, only some queries.
func TestNewEngineFailsOnDigits(t *testing.T) {
	if _, err := New.Find("python 3"); err == nil {
		t.Error("new engine: want an error for a query with a digit")
	}
	if _, err := Old.Find("python 3"); err != nil {
		t.Errorf("old engine: %v", err)
	}
}
