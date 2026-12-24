package release

import (
	"context"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"testing"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"

	v1 "bookstore.example/model-release/api/v1alpha1"
	"bookstore.example/model-release/internal/gate"
)

// world is a whole cluster in a few maps. It counts writes, can kill the
// controller right after any of them, and checks the invariants after each.
type world struct {
	t        *testing.T
	now      time.Time
	releases []v1.ModelRelease
	jobs     map[string]bool
	evals    map[string]int // evaluation Jobs ever created, per release
	records  map[string]string
	slots    map[string]string // slot -> model digest, when running
	names    map[string]string // slot -> the release it was deployed for
	weights  map[string]int
	totals   map[string]*v1.Counters
	// behaviour of a model, by digest
	score   map[string]gate.Result
	errors  map[string]int // percent of its requests that fail
	slowPct map[string]int
	dies    map[string]bool // stops being ready once it has half the traffic
	down    map[string]bool
	traffic int  // requests per second that reach the route
	taken   bool // a person owns the route

	startup int            // how many times a new copy says it is not ready
	warm    map[string]int // what is left of that, per slot
	verify  JobState       // how a verify Job ends
	lose    bool           // the next read of the shards finds one gone
	lost    int            // evaluations that had to run again for that
	made    int            // objects created, for their UIDs

	writes, killAt int
	failed         map[string]bool // releases whose traffic check has failed
	problems       []string
}

type killed struct{}

func newWorld(t *testing.T) *world {
	return &world{t: t, now: time.Unix(1_800_000_000, 0), jobs: map[string]bool{}, evals: map[string]int{},
		records: map[string]string{}, slots: map[string]string{}, names: map[string]string{}, weights: map[string]int{},
		totals: map[string]*v1.Counters{Blue: {}, Green: {}}, score: map[string]gate.Result{},
		errors: map[string]int{}, slowPct: map[string]int{}, warm: map[string]int{}, verify: JobSucceeded, dies: map[string]bool{}, down: map[string]bool{}, traffic: 10, failed: map[string]bool{}}
}

func result(right int) gate.Result {
	return gate.Result{MC: strings.Repeat("01800", right) + strings.Repeat("10800", 100-right), Gen: strings.Repeat("1", right) + strings.Repeat("0", 100-right)}
}

func digest(c string) string { return strings.Repeat(c, 64) }

// uid is new for every object, as the API server's is.
func (w *world) uid() types.UID {
	w.made++
	return types.UID(fmt.Sprintf("%08d-uid", w.made))
}

// add creates a release of the model c, with that many right answers.
func (w *world) add(name, c string, right int) {
	w.score[digest(c)] = result(right)
	w.now = w.now.Add(time.Second)
	w.releases = append(w.releases, v1.ModelRelease{
		ObjectMeta: metav1.ObjectMeta{Name: name, UID: w.uid(), CreationTimestamp: metav1.NewTime(w.now)},
		Spec: v1.Spec{Route: "llm", Model: digest(c), Image: "engine@sha256:x", Questions: digest("9"), CPU: "1",
			Margins: v1.Margins{Accuracy: 30, GoldProbability: 20, Contains: 30, Agreement: 950},
			Traffic: v1.Traffic{Steps: []int{10, 50, 100}, HoldSeconds: 10, DeadlineSeconds: 60,
				MinRequests: 20, LatencyLimitMs: 2500, MaxSlowPercent: 5, MaxErrorPercent: 2}},
	})
}

func (w *world) get(name string) *v1.ModelRelease {
	for i := range w.releases {
		if w.releases[i].Name == name {
			return &w.releases[i]
		}
	}
	w.t.Fatalf("no release %s", name)
	return nil
}

// wrote counts one write, checks the world, and may kill the controller.
func (w *world) wrote() {
	w.writes++
	w.check()
	if w.writes == w.killAt {
		panic(killed{})
	}
}

func (w *world) check() {
	bad := func(format string, a ...any) {
		if p := fmt.Sprintf(format, a...); !slices.Contains(w.problems, p) {
			w.problems = append(w.problems, p)
		}
	}
	shifting := 0
	for _, r := range w.releases {
		if r.Status.Phase == v1.Shifting {
			shifting++
		}
		if w.evals[r.Name] > 1+w.lost {
			bad("%s was evaluated %d times", r.Name, w.evals[r.Name])
		}
	}
	if shifting > 1 {
		bad("%d releases shift at once", shifting)
	}
}

// Invariants about traffic are checked where traffic moves.
func (w *world) Weights(_ context.Context, _, slot string, percent int) error {
	if w.taken {
		return fmt.Errorf("%w: conflict with a person", ErrTaken)
	}
	if w.weights[slot] == percent && w.weights[other(slot)] == 100-percent {
		return nil
	}
	for s, p := range map[string]int{slot: percent, other(slot): 100 - percent} {
		if p <= w.weights[s] {
			continue
		}
		model := w.slots[s]
		passed, serving := false, false
		for _, r := range w.releases {
			if r.Spec.Model != model {
				continue
			}
			if r.Status.Phase == v1.Released {
				serving = true
			}
			if sc := r.Status.Scores; sc != nil && sc.Pass && sc.Model == model {
				passed = true
			}
			if r.Status.Phase == v1.Shifting && w.failed[r.Name] {
				w.problems = append(w.problems, fmt.Sprintf("%s: weight went up to %d after a failed check", r.Name, p))
			}
		}
		if !passed && !serving {
			w.problems = append(w.problems, fmt.Sprintf("traffic for slot %s without a passed evaluation", s))
		}
	}
	w.weights = map[string]int{slot: percent, other(slot): 100 - percent}
	w.wrote()
	return nil
}

func (w *world) Releases(context.Context) ([]v1.ModelRelease, error) {
	var out []v1.ModelRelease
	for _, r := range w.releases {
		out = append(out, *r.DeepCopy())
	}
	return out, nil
}

func (w *world) SaveStatus(_ context.Context, r *v1.ModelRelease) error {
	if r.Status.Rollback != "" {
		w.failed[r.Name] = true
	}
	*w.get(r.Name) = *r.DeepCopy()
	w.wrote()
	return nil
}

func (w *world) Job(_ context.Context, r *v1.ModelRelease, kind, name string) (string, JobState, string, error) {
	if name == "" {
		name = fmt.Sprintf("%s-%s-generated%d", r.Name, kind, w.writes)
	}
	done, ok := w.jobs[name]
	if !ok {
		w.jobs[name] = false
		if kind == "evaluate" {
			w.evals[r.Name]++
		}
		w.wrote()
		return name, JobRunning, "", nil
	}
	if !done {
		return name, JobRunning, "", nil
	}
	if kind == "verify" {
		return name, w.verify, "", nil
	}
	return name, JobSucceeded, "", nil
}

// Jobs finish when the world moves on.
func (w *world) tick() {
	w.now = w.now.Add(2 * time.Second)
	for j := range w.jobs {
		w.jobs[j] = true
	}
	for _, s := range []string{Blue, Green} {
		n := 2 * w.traffic * w.weights[s] / 100
		c, model := w.totals[s], w.slots[s]
		c.Total += n
		if w.dies[model] && w.weights[s] >= 50 {
			w.down[model] = true
		}
		if model == "" {
			c.Errors += n
		} else {
			c.Errors += n * w.errors[model] / 100
			c.Slow += n * w.slowPct[model] / 100
		}
	}
}

func (w *world) Shards(_ context.Context, job string) ([]string, error) {
	name, _, _ := strings.Cut(job, "-evaluate-")
	s, err := w.score[w.get(name).Spec.Model].Encode()
	if w.lose {
		w.lose, w.lost = false, w.lost+1
		return []string{""}, err
	}
	return []string{s}, err
}
func (w *world) DeleteJob(_ context.Context, job string) error {
	delete(w.jobs, job)
	w.wrote()
	return nil
}
func (w *world) Record(_ context.Context, r *v1.ModelRelease, data string) error {
	if _, ok := w.records[r.Name+"/"+key(r)]; !ok {
		w.records[r.Name+"/"+key(r)] = data
		w.wrote()
	}
	return nil
}
func (w *world) Recorded(_ context.Context, r *v1.ModelRelease) (string, bool, error) {
	d, ok := w.records[r.Name+"/"+key(r)]
	return d, ok, nil
}
func (w *world) Deploy(_ context.Context, slot string, r *v1.ModelRelease) error {
	if w.slots[slot] == r.Spec.Model && w.names[slot] != r.Name {
		w.names[slot] = r.Name
		w.wrote()
	}
	if w.slots[slot] != r.Spec.Model {
		if w.weights[slot] > 0 && w.slots[slot] != "" {
			w.problems = append(w.problems, "slot "+slot+" was replaced while it served")
		}
		w.slots[slot], w.names[slot], w.warm[slot] = r.Spec.Model, r.Name, w.startup
		w.wrote()
	}
	return nil
}
func (w *world) Ready(_ context.Context, slot string) (bool, error) {
	if w.slots[slot] != "" && w.warm[slot] > 0 {
		w.warm[slot]--
		return false, nil
	}
	return w.slots[slot] != "" && !w.down[w.slots[slot]], nil
}

// Runs keeps the name of a stopped slot, as a Deployment at 0 replicas does.
func (w *world) Runs(_ context.Context, slot string) (string, error) {
	return w.names[slot], nil
}
func (w *world) Stop(_ context.Context, slot string) error {
	if w.weights[slot] > 0 {
		w.problems = append(w.problems, "slot "+slot+" was stopped while it had traffic")
	}
	if w.slots[slot] != "" {
		delete(w.slots, slot)
		w.wrote()
	}
	return nil
}
func (w *world) Counters(_ context.Context, _, slot string, _ int) (v1.Counters, error) {
	return *w.totals[slot], nil
}

// step runs one reconcile of each release. A kill loses the controller, and
// nothing else: the next call builds a new one.
func (w *world) step() {
	for i := range w.releases {
		func() {
			defer func() {
				if p := recover(); p != nil {
					if _, ok := p.(killed); !ok {
						panic(p)
					}
				}
			}()
			c := &Controller{Cluster: w, Now: func() time.Time { return w.now }}
			if _, err := c.Reconcile(context.Background(), w.releases[i].Name); err != nil {
				w.t.Fatalf("reconcile: %v", err)
			}
		}()
	}
}

func (w *world) settle() {
	for range 200 {
		w.step()
		w.tick()
		done := true
		for _, r := range w.releases {
			done = done && r.Status.Phase.Done()
		}
		if done {
			return
		}
	}
}

func (w *world) outcome() string {
	var s []string
	for _, r := range w.releases {
		s = append(s, strings.TrimSuffix(fmt.Sprintf("%s=%s/%s", r.Name, r.Status.Phase, r.Status.Reason), "/"))
	}
	return fmt.Sprintf("%s weights blue=%d green=%d", strings.Join(s, " "), w.weights[Blue], w.weights[Green])
}

// The controller's log is noise here; a failing test prints the world.
func TestMain(m *testing.M) {
	slog.SetDefault(slog.New(slog.DiscardHandler))
	m.Run()
}
