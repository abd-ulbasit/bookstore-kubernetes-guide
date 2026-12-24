package release

import (
	"math/rand/v2"
	"slices"
	"strings"
	"testing"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

// scenarios each start with release v1 serving model a and then add one more.
var scenarios = []struct {
	name  string
	setup func(w *world)
	want  string
}{
	{"a good release", func(w *world) { w.add("v2", "b", 60) },
		"v1=Released/FirstRelease v2=Released weights blue=0 green=100"},
	{"a worse model", func(w *world) { w.add("v2", "b", 40) },
		"v1=Released/FirstRelease v2=Rejected/WorseAccuracy weights blue=100 green=0"},
	{"a slow copy", func(w *world) { w.add("v2", "b", 60); w.slowPct[digest("b")] = 100 },
		"v1=Released/FirstRelease v2=RolledBack/TooSlow weights blue=100 green=0"},
	{"a failing copy", func(w *world) { w.add("v2", "b", 60); w.errors[digest("b")] = 50 },
		"v1=Released/FirstRelease v2=RolledBack/TooManyErrors weights blue=100 green=0"},
	{"a copy that goes away at 50 percent", func(w *world) { w.add("v2", "b", 60); w.dies[digest("b")] = true },
		"v1=Released/FirstRelease v2=RolledBack/NotReady weights blue=100 green=0"},
	{"nobody calls", func(w *world) { w.add("v2", "b", 60); w.traffic = 0 },
		"v1=Released/FirstRelease v2=NeedsPerson/TooFewRequests weights blue=100 green=0"},
	{"a person holds the route", func(w *world) { w.add("v2", "b", 60); w.taken = true },
		"v1=Released/FirstRelease v2=NeedsPerson/RouteTaken weights blue=100 green=0"},
}

// served returns a world in which model a already serves.
func served(t *testing.T) *world {
	w := newWorld(t)
	w.add("v1", "a", 60)
	w.settle()
	if got := w.outcome(); got != "v1=Released/FirstRelease weights blue=100 green=0" {
		t.Fatalf("first release: %s %v", got, w.problems)
	}
	return w
}

func TestDecisions(t *testing.T) {
	for _, s := range scenarios {
		t.Run(s.name, func(t *testing.T) {
			w := served(t)
			s.setup(w)
			w.settle()
			if got := w.outcome(); got != s.want || len(w.problems) > 0 {
				t.Fatalf("got  %s\nwant %s\n%s", got, s.want, strings.Join(w.problems, "\n"))
			}
		})
	}
}

// TestKilledAfterEveryWrite runs each scenario once per write it makes, and
// kills the controller right after that write. The end must not change.
func TestKilledAfterEveryWrite(t *testing.T) {
	total := 0
	for _, s := range scenarios {
		t.Run(s.name, func(t *testing.T) {
			w := served(t)
			before := w.writes
			s.setup(w)
			w.settle()
			writes := w.writes - before
			total += writes
			for k := 1; k <= writes; k++ {
				w := served(t)
				s.setup(w)
				w.killAt = w.writes + k
				w.settle()
				if got := w.outcome(); got != s.want || len(w.problems) > 0 {
					t.Fatalf("killed after write %d of %d:\ngot  %s\nwant %s\n%s", k, writes, got, s.want, strings.Join(w.problems, "\n"))
				}
			}
			t.Logf("%s takes %d writes", s.name, writes)
		})
	}
	t.Logf("%d kill points in all", total)
}

// TestRandomWalk piles releases on each other while the controller is killed at
// random, models misbehave, traffic stops and a person takes the route and
// gives it back. Only the invariants are asserted.
func TestRandomWalk(t *testing.T) {
	ends := map[string]int{}
	for seed := range 400 {
		rng := rand.New(rand.NewPCG(12, uint64(seed)))
		w := served(t)
		for i := range 4 {
			c := string(rune('b' + i))
			w.add("r"+c, c, 40+rng.IntN(30))
			if rng.IntN(4) == 0 {
				w.errors[digest(c)] = 50
			}
			if rng.IntN(4) == 0 {
				w.slowPct[digest(c)] = 50
			}
			w.dies[digest(c)] = rng.IntN(8) == 0
		}
		for range 600 {
			switch rng.IntN(40) {
			case 0:
				w.killAt = w.writes + 1 + rng.IntN(3)
			case 1:
				w.traffic = rng.IntN(2) * 10
			case 2:
				w.taken = rng.IntN(4) == 0
			}
			w.step()
			w.tick()
		}
		w.killAt, w.traffic, w.taken = 0, 10, false
		w.settle()
		if len(w.problems) > 0 {
			t.Fatalf("seed %d: %s\n%s", seed, w.outcome(), strings.Join(w.problems[:1], "\n"))
		}
		for _, r := range w.releases[1:] {
			if !r.Status.Phase.Done() {
				t.Fatalf("seed %d: not finished: %s", seed, w.outcome())
			}
			// A rollback that was decided is finished, unless a person stopped it.
			if r.Status.Rollback != "" && r.Status.Reason != "RouteTaken" && r.Status.Weight != 0 {
				t.Fatalf("seed %d: unfinished rollback: %s", seed, w.outcome())
			}
			ends[string(r.Status.Phase)]++
		}
	}
	var keys []string
	for k := range ends {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	for _, k := range keys {
		t.Logf("where the walks ended: %-12s %d", k, ends[k])
	}
	for _, p := range []v1.Phase{v1.Released, v1.Rejected, v1.RolledBack, v1.NeedsPerson} {
		if ends[string(p)] == 0 {
			t.Errorf("the walks never reached %s", p)
		}
	}
}

func TestJudge(t *testing.T) {
	tr := v1.Traffic{MinRequests: 20, MaxSlowPercent: 5, MaxErrorPercent: 2}
	for _, c := range []struct {
		seen v1.Counters
		want verdict
	}{
		{v1.Counters{}, tooFew},
		{v1.Counters{Total: 19}, tooFew},
		{v1.Counters{Total: 100, Errors: 2, Slow: 5}, healthy},
		{v1.Counters{Total: 100, Errors: 3}, errored},
		{v1.Counters{Total: 100, Slow: 6}, slow},
	} {
		if got := judge(c.seen, tr); got != c.want {
			t.Errorf("judge(%+v) = %s, want %s", c.seen, got, c.want)
		}
	}
}

func TestParse(t *testing.T) {
	page := `envoy_cluster_upstream_rq_completed{envoy_cluster_name="c/backend/1"} 10
envoy_cluster_upstream_rq_completed{envoy_cluster_name="c/backend/0"} 99
envoy_cluster_upstream_rq_xx{envoy_response_code_class="5",envoy_cluster_name="c/backend/1"} 2
envoy_cluster_upstream_rq_xx{envoy_response_code_class="2",envoy_cluster_name="c/backend/1"} 8
envoy_cluster_upstream_rq_time_bucket{envoy_cluster_name="c/backend/1",le="2500"} 5
envoy_cluster_upstream_rq_time_bucket{envoy_cluster_name="c/backend/1",le="5000"} 7
envoy_cluster_upstream_rq_time_count{envoy_cluster_name="c/backend/1"} 8
`
	if got := Parse(page, "c/backend/1", 2500); got != (v1.Counters{Total: 10, Errors: 2, Slow: 3}) {
		t.Fatalf("%+v", got)
	}
}
