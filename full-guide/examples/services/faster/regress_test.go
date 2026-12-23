package faster

import (
	"os"
	"testing"
	"time"
)

// The regression gate. Allocation and work counts do not depend on how busy
// the machine is, so they have tight limits. Time does, so its limit is wide:
// it catches a change that is several times slower and nothing smaller.

func TestSummaryAllocationBudget(t *testing.T) {
	if raceEnabled {
		t.Skip("the race detector changes allocation counts")
	}
	orders := NewStore(1, 200).Orders(1)
	f := summaryImpl(t)
	got := testing.AllocsPerRun(50, func() { _, _ = f(1, orders) })
	// Per 200-order response. Measured with the Go version in the Dockerfile:
	// update both together.
	const budget = 5
	if got > budget {
		t.Fatalf("%.0f allocations per response, budget %d", got, budget)
	}
	t.Logf("%.0f allocations per response, budget %d", got, budget)
}

func TestSummaryTimeLimit(t *testing.T) {
	if os.Getenv("PERF_TIME") != "1" {
		t.Skip("set PERF_TIME=1 to check the time limit")
	}
	orders := NewStore(1, 200).Orders(1)
	f := summaryImpl(t)
	const limit = 2 * time.Millisecond
	best := time.Duration(1<<63 - 1)
	// The best of 20 is the run least disturbed by the rest of the machine.
	for range 20 {
		start := time.Now()
		if _, err := f(1, orders); err != nil {
			t.Fatal(err)
		}
		best = min(best, time.Since(start))
	}
	if best > limit {
		t.Fatalf("best of 20 took %v, limit %v", best, limit)
	}
	t.Logf("best of 20 took %v, limit %v", best, limit)
}
