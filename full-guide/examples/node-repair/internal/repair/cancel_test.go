//go:build rebuild

package repair

import (
	"testing"
	"time"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

// The acceptance checks for "Rebuild it": a repair whose signal clears before
// the drain starts is cancelled.

// waiting returns a world where n0 is being repaired and n1 waits for the limit.
func waiting(t *testing.T) *world {
	w := newWorld(t, 4)
	w.signal("n0", true)
	w.signal("n1", true)
	w.now = w.now.Add(time.Minute)
	w.run(6)
	return w
}

func end(w *world, node string) string {
	for _, r := range w.repairs() {
		if r.Spec.NodeName == node {
			return string(r.Status.Phase) + "/" + r.Status.Reason
		}
	}
	return ""
}

func TestCancelWhileWaiting(t *testing.T) {
	w := waiting(t)
	w.signal("n1", false)
	w.run(3)
	if got := end(w, "n1"); got != "Returned/Cancelled" || tainted(w.node("n1")) {
		t.Fatalf("n1: %s", got)
	}
	// The next incident on the same node is a new repair.
	w.signal("n1", true)
	w.now = w.now.Add(time.Minute)
	w.run(3)
	if p, _ := w.phase("n1"); p == "" {
		t.Fatal("a new signal opened no repair")
	}
}

func TestCancelLeavesAPersonsCordon(t *testing.T) {
	w := newWorld(t, 3)
	w.cordon("n0", true)
	w.signal("n0", true)
	w.now = w.now.Add(time.Minute)
	w.run(3)
	w.signal("n0", false)
	w.run(3)
	if got := end(w, "n0"); got != "Returned/Cancelled" || !w.node("n0").Spec.Unschedulable {
		t.Fatalf("n0: %s", got)
	}
}

func TestNoCancelOnceDraining(t *testing.T) {
	w := waiting(t)
	w.signal("n0", false)
	w.run(3)
	if p, _ := w.phase("n0"); p == "" || !tainted(w.node("n0")) {
		t.Fatalf("a drain that had started was cancelled: %s", end(w, "n0"))
	}
}

// The controller can die after the taint and before the phase is written. Such a
// repair says Suspected, and cancelling it would leave the taint behind.
func TestNoCancelOfATaintedNode(t *testing.T) {
	for k := 1; k < 6; k++ {
		w := newWorld(t, 3)
		w.dieAt = k
		w.signal("n0", true)
		w.now = w.now.Add(time.Minute)
		for i := 0; i < 12 && !tainted(w.node("n0")); i++ {
			w.pass("n0")
		}
		w.signal("n0", false)
		for range 12 {
			w.run(1)
			w.finishJobs(true)
		}
		w.report()
		if end(w, "n0") != string(v1.Returned)+"/" || tainted(w.node("n0")) {
			t.Fatalf("killed after write %d: %s, tainted=%v", k, end(w, "n0"), tainted(w.node("n0")))
		}
	}
}
