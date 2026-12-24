package repair

import (
	"context"
	"fmt"
	"math/rand"
	"slices"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
)

// check runs after every write the controller makes. It compares the cluster
// with the previous check, so it sees each taint go on and off, and a second one.
func (w *world) check() {
	nodes := w.nodes()
	down := len(slices.DeleteFunc(slices.Clone(nodes), func(n corev1.Node) bool { return !out(&n) }))
	for i := range nodes {
		n := &nodes[i]
		was := w.held[n.Name]
		switch {
		case tainted(n) && !was:
			max, _ := w.ctl.maxOut(len(nodes))
			if down > max {
				w.broken = append(w.broken, fmt.Sprintf("write %d: took %s out, making %d out, limit %d", w.writes, n.Name, down, max))
			}
			w.passed[n.Name] = false
		case !tainted(n) && was:
			if !w.passed[n.Name] {
				w.broken = append(w.broken, fmt.Sprintf("write %d: %s returned without a passed test", w.writes, n.Name))
			}
		}
		ours := slices.DeleteFunc(slices.Clone(n.Spec.Taints), func(t corev1.Taint) bool { return t.Key != TaintKey })
		if len(ours) > 1 {
			w.broken = append(w.broken, fmt.Sprintf("write %d: %s carries our taint %d times", w.writes, n.Name, len(ours)))
		}
		w.held[n.Name] = tainted(n)
	}
	perIncident := map[string]int{}
	for _, node := range w.started {
		perIncident[node]++
	}
	for node, n := range perIncident {
		incidents := 0
		for _, r := range w.repairs() {
			if r.Spec.NodeName == node {
				incidents++
			}
		}
		if n > incidents+w.deleted[node] {
			w.broken = append(w.broken, fmt.Sprintf("write %d: %d repairs for %d incidents on %s", w.writes, n, incidents, node))
		}
	}
}

func (w *world) report() {
	for _, b := range w.broken {
		w.t.Error(b)
	}
}

// TestKilledAfterEveryWrite runs one incident to the end once for each write the
// controller makes, killing it right after that write and starting a new one.
func TestKilledAfterEveryWrite(t *testing.T) {
	incident := func(dieAt int) *world {
		w := newWorld(t, 4, pod("app", "n0"))
		w.dieAt = dieAt
		w.signal("n0", true)
		w.now = w.now.Add(time.Minute)
		for range 20 {
			w.run(1)
			w.finishJobs(true)
			if p, _ := w.phase("n0"); p == "Drained" || p == "Repaired" {
				w.signal("n0", false) // the repair worked
			}
		}
		return w
	}
	clean := incident(0)
	clean.report()
	t.Logf("the incident takes %d writes", clean.writes)
	if clean.writes < 8 {
		t.Fatalf("only %d writes; the incident did not run", clean.writes)
	}
	for k := 1; k <= clean.writes; k++ {
		t.Run(fmt.Sprintf("write %d of %d", k, clean.writes), func(t *testing.T) {
			w := incident(k)
			w.t = t
			w.report()
			if len(w.started) != 1 {
				t.Errorf("repairs started: %d, want 1", len(w.started))
			}
			if n := w.node("n0"); tainted(n) || len(w.repairs()) != 1 || w.repairs()[0].Status.Phase != "Returned" {
				t.Errorf("not returned: %v", w.repairs())
			}
		})
	}
}

// TestRandomWalk throws random events at the controller and kills it at random
// writes. A failure prints its seed.
func TestRandomWalk(t *testing.T) {
	totals := map[string]int{}
	for seed := range int64(150) {
		rng := rand.New(rand.NewSource(seed))
		w := newWorld(t, 6, pod("app-a", "n0"), pod("app-b", "n1"))
		w.cfg.MaxOut.IntVal = 2
		w.start()
		for range 250 {
			name := fmt.Sprintf("n%d", rng.Intn(6))
			switch rng.Intn(12) {
			case 0:
				w.signal(name, true)
			case 1:
				w.signal(name, false)
			case 2:
				if rng.Intn(3) == 0 {
					w.cordon(name, !w.node(name).Spec.Unschedulable)
				}
			case 3:
				w.finishJobs(rng.Intn(5) > 0)
			case 4:
				w.now = w.now.Add(time.Duration(rng.Intn(120)) * time.Second)
			case 5:
				w.dieAt = w.writes + 1 + rng.Intn(3)
			case 6:
				w.personClears(name, rng)
			default:
				w.pass(name)
			}
		}
		w.report()
		if t.Failed() {
			t.Fatalf("seed %d", seed)
		}
		for _, r := range w.repairs() {
			totals[string(r.Status.Phase)+"/"+r.Status.Reason]++
		}
		totals["repairs started"] += len(w.started)
	}
	t.Logf("where the walks stopped, NodeRepairs by phase/reason: %v", totals)
	if totals["Returned/"] == 0 {
		t.Error("no walk returned a node; the walk is not reaching the end")
	}
}

// personClears is a person handling a stopped repair: the object is deleted and,
// if the node is fit, the taint taken off.
func (w *world) personClears(name string, rng *rand.Rand) {
	for _, r := range w.repairs() {
		if r.Spec.NodeName == name && r.Status.Phase == "NeedsPerson" && rng.Intn(2) == 0 {
			w.deleted[name]++
			must(w.t, w.base.Delete(context.Background(), &r))
			n := w.node(name)
			var keep []corev1.Taint
			for _, taint := range n.Spec.Taints {
				if taint.Key != TaintKey {
					keep = append(keep, taint)
				}
			}
			n.Spec.Taints = keep
			must(w.t, w.base.Update(context.Background(), n))
			w.held[name] = false
		}
	}
}
