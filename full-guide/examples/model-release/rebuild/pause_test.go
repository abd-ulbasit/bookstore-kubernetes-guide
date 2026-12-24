//go:build rebuild

package release

import (
	"testing"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

// halfway returns a world in which v2 has 10 percent and has just been paused.
func halfway(t *testing.T) *world {
	w := served(t)
	w.add("v2", "b", 60)
	for range 40 {
		w.step()
		w.tick()
		if w.weights[Green] == 10 {
			w.get("v2").Spec.Paused = true
			return w
		}
	}
	t.Fatal("never reached 10 percent")
	return nil
}

func TestPauseHoldsTheWeights(t *testing.T) {
	w := halfway(t)
	run(w, 200) // every step is a new controller, so this is also a restart
	if r := w.get("v2"); r.Status.Phase != v1.Shifting || w.weights[Green] != 10 {
		t.Fatalf("paused, yet: %s", w.outcome())
	}
	w.get("v2").Spec.Paused = false
	w.settle()
	if got, want := w.outcome(), "v1=Released/FirstRelease v2=Released weights blue=0 green=100"; got != want {
		t.Fatalf("after resume: %s", got)
	}
}

func TestPauseIsNotJudged(t *testing.T) {
	w := halfway(t)
	// What goes wrong while paused is not held against the step after it, and
	// a pause longer than the deadline is not silence.
	w.errors[digest("b")] = 100
	run(w, 100)
	w.errors[digest("b")] = 0
	w.get("v2").Spec.Paused = false
	w.traffic = 0
	run(w, 3)
	if r := w.get("v2"); r.Status.Phase != v1.Shifting || r.Status.Rollback != "" {
		t.Fatalf("judged on what happened during the pause: %s %s", w.outcome(), r.Status.Message)
	}
	w.traffic = 10
	w.settle()
	if got, want := w.outcome(), "v1=Released/FirstRelease v2=Released weights blue=0 green=100"; got != want {
		t.Fatalf("after resume: %s", got)
	}
}

func TestPauseBeforeTheFirstStep(t *testing.T) {
	w := served(t)
	w.add("v2", "b", 60)
	w.get("v2").Spec.Paused = true
	run(w, 100)
	if w.weights[Green] != 0 {
		t.Fatalf("a paused release took traffic: %s", w.outcome())
	}
	// Resumed long after the deadline, its copy takes a few rounds to be ready.
	w.startup = 3
	w.get("v2").Spec.Paused = false
	w.settle()
	if got, want := w.outcome(), "v1=Released/FirstRelease v2=Released weights blue=0 green=100"; got != want {
		t.Fatalf("after resume: %s", got)
	}
}

func TestPauseHoldsTheFirstRelease(t *testing.T) {
	w := newWorld(t)
	w.add("v1", "a", 60)
	w.get("v1").Spec.Paused = true
	run(w, 100)
	if w.weights[Blue] != 0 {
		t.Fatalf("a paused first release took traffic: %s", w.outcome())
	}
	w.get("v1").Spec.Paused = false
	w.settle()
	if got, want := w.outcome(), "v1=Released/FirstRelease weights blue=100 green=0"; got != want {
		t.Fatalf("after resume: %s", got)
	}
}

func TestPauseDoesNotStopARollback(t *testing.T) {
	w := halfway(t)
	r := w.get("v2")
	r.Status.Rollback, r.Status.Phase = "TooSlow", v1.Shifting
	run(w, 5)
	if got, want := w.outcome(), "v1=Released/FirstRelease v2=RolledBack/TooSlow weights blue=100 green=0"; got != want {
		t.Fatalf("got %s", got)
	}
}
