package main

import (
	"bytes"
	"fmt"
	"os"
	"runtime/pprof"
	"strings"
	"testing"
)

// TestMain fails the run if any goroutine is left blocked for ever. The
// goroutineleak profile (Go 1.27) asks the garbage collector which blocked
// goroutines can never be woken. It does not see a goroutine that waits for
// the network or a timer, or one blocked on something a live variable still
// reaches.
func TestMain(m *testing.M) {
	code := m.Run()
	var report bytes.Buffer
	if err := pprof.Lookup("goroutineleak").WriteTo(&report, 1); err != nil {
		fmt.Fprintln(os.Stderr, "leak profile:", err)
		code = 1
	} else if !strings.HasPrefix(report.String(), "goroutineleak profile: total 0\n") {
		fmt.Fprintf(os.Stderr, "leaked goroutines:\n%s", report.String())
		code = 1
	}
	os.Exit(code)
}

// Deliberate leak, run only on request, to show what the check reports.
func TestLeakOnPurpose(t *testing.T) {
	if os.Getenv("LEAK_ON_PURPOSE") == "" {
		t.Skip("set LEAK_ON_PURPOSE=1 to see the leak check fail")
	}
	ch := make(chan int)
	go func() { ch <- 1 }() // nobody will ever receive
}
