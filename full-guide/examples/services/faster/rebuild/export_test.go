package rebuild

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"testing"
	"time"
)

func items(n int) []Item {
	out := make([]Item, n)
	for i := range out {
		out[i] = Item{SKU: fmt.Sprintf("book-%07d", i), Stock: i % 40}
	}
	return out
}

// countingWriter records what reached the destination, and in how many calls.
type countingWriter struct {
	calls int
	data  []byte
}

func (c *countingWriter) Write(p []byte) (int, error) {
	c.calls++
	c.data = append(c.data, p...)
	return len(p), nil
}

type failingWriter struct{}

func (failingWriter) Write([]byte) (int, error) { return 0, errors.New("disk full") }

// The result must not change.
func TestOutputUnchanged(t *testing.T) {
	var w countingWriter
	if err := Export(&w, items(10_000)); err != nil {
		t.Fatal(err)
	}
	const want = "352b344e90a2aeae87cded35b9e579184b0eed6cc43ec7ecf2bfc1764e79fcbd"
	if got := fmt.Sprintf("%x", sha256.Sum256(w.data)); got != want {
		t.Fatalf("output changed: sha256 %s", got)
	}
}

// An export that failed must not report success.
func TestErrorsAreReturned(t *testing.T) {
	for _, n := range []int{1, 10_000} {
		if Export(failingWriter{}, items(n)) == nil {
			t.Fatalf("%d items: the write error was lost", n)
		}
	}
}

// The target. Run it with REBUILD_TARGET=1.
func TestTarget(t *testing.T) {
	if os.Getenv("REBUILD_TARGET") != "1" {
		t.Skip("set REBUILD_TARGET=1")
	}
	f, err := os.CreateTemp(t.TempDir(), "export")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	in := items(10_000)
	start := time.Now()
	if err := Export(f, in); err != nil {
		t.Fatal(err)
	}
	took := time.Since(start)
	var w countingWriter
	if err := Export(&w, in); err != nil {
		t.Fatal(err)
	}
	t.Logf("10000 rows: %d writes to the destination, %v into a file", w.calls, took.Round(100*time.Microsecond))
	if w.calls > 100 {
		t.Errorf("target: at most 100 writes to the destination, got %d", w.calls)
	}
	if took > 10*time.Millisecond {
		t.Errorf("target: at most 10ms, took %v", took)
	}
}
