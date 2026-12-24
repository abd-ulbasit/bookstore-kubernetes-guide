package repair

import (
	"context"
	"strings"
	"testing"
	"time"

	policyv1 "k8s.io/api/policy/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/util/intstr"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

func TestHoldTime(t *testing.T) {
	w := newWorld(t, 3)
	for range 5 { // a flapping signal, never True for the 30s hold
		w.signal("n0", true)
		w.run(10)
		w.signal("n0", false)
		w.run(1)
	}
	if len(w.repairs()) != 0 {
		t.Fatalf("a flapping signal opened %d repairs", len(w.repairs()))
	}
	w.signal("n0", true)
	w.run(32)
	if p, _ := w.phase("n0"); p == "" {
		t.Fatal("a signal that held opened no repair")
	}
}

func TestDecisions(t *testing.T) {
	for _, c := range []struct {
		name   string
		nodes  int
		max    intstr.IntOrString
		before func(*world)
		bad    []string
		want   map[string]string // node -> phase/reason
	}{
		{name: "the limit holds", nodes: 4, max: intstr.FromInt32(1), bad: []string{"n0", "n1"},
			want: map[string]string{"n0": "Repaired/", "n1": "Suspected/Limit"}},
		{name: "a person's cordon counts", nodes: 4, max: intstr.FromInt32(1), bad: []string{"n0"},
			before: func(w *world) { w.cordon("n3", true) }, want: map[string]string{"n0": "Suspected/Limit"}},
		{name: "a person's node is left alone", nodes: 4, max: intstr.FromInt32(2), bad: []string{"n0"},
			before: func(w *world) { w.cordon("n0", true) }, want: map[string]string{"n0": "Suspected/Cordoned"}},
		{name: "a percentage rounds down", nodes: 3, max: intstr.FromString("25%"), bad: []string{"n0"},
			want: map[string]string{"n0": "Suspected/Limit"}},
		{name: "the breaker", nodes: 4, max: intstr.FromInt32(1), bad: []string{"n0", "n1", "n2"},
			want: map[string]string{"n0": "NeedsPerson/BreakerOpen", "n1": "NeedsPerson/BreakerOpen", "n2": "NeedsPerson/BreakerOpen"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			w := newWorld(t, c.nodes)
			w.cfg.MaxOut = c.max
			w.start()
			if c.before != nil {
				c.before(w)
			}
			for _, n := range c.bad {
				w.signal(n, true)
			}
			w.now = w.now.Add(time.Minute)
			w.run(6)
			w.report()
			for node, want := range c.want {
				p, reason := w.phase(node)
				if got := string(p) + "/" + reason; got != want {
					t.Errorf("%s: %s, want %s", node, got, want)
				}
			}
		})
	}
}

// A budget that refuses the eviction ends in NeedsPerson with the node still
// held; the Pod is never deleted.
func TestDrainNeverForces(t *testing.T) {
	w := newWorld(t, 3, pod("app", "n0"))
	w.ctl.Client = interceptor.NewClient(w.ctl.Client.(client.WithWatch), interceptor.Funcs{
		SubResourceCreate: func(_ context.Context, _ client.Client, _ string, _, s client.Object, _ ...client.SubResourceCreateOption) error {
			if _, ok := s.(*policyv1.Eviction); ok {
				return apierrors.NewTooManyRequests("disruption budget", 1)
			}
			return nil
		},
	})
	w.signal("n0", true)
	w.now = w.now.Add(time.Minute)
	w.run(70)
	p, reason := w.phase("n0")
	if p != v1.NeedsPerson || reason != "DrainTimeout" || !tainted(w.node("n0")) {
		t.Fatalf("%s/%s tainted=%v", p, reason, tainted(w.node("n0")))
	}
	if msg := w.repairs()[0].Status.Message; !strings.Contains(msg, "apps/app") || len(w.started) != 0 {
		t.Fatalf("message %q, repairs %d", msg, len(w.started))
	}
}

func TestFailedTestGoesToAPerson(t *testing.T) {
	w := newWorld(t, 3)
	w.signal("n0", true)
	w.now = w.now.Add(time.Minute)
	w.run(6)
	w.finishJobs(false)
	w.run(20)
	p, reason := w.phase("n0")
	if p != v1.NeedsPerson || reason != "TestFailed" || !tainted(w.node("n0")) || len(w.started) != 1 {
		t.Fatalf("%s/%s, repairs %d", p, reason, len(w.started))
	}
}

// A cordon that a person adds while we hold the node is still there afterwards.
func TestPersonsCordonSurvives(t *testing.T) {
	w := newWorld(t, 3)
	w.signal("n0", true)
	w.now = w.now.Add(time.Minute)
	w.run(6)
	w.cordon("n0", true)
	w.signal("n0", false)
	w.finishJobs(true)
	w.run(5)
	n := w.node("n0")
	if tainted(n) || !n.Spec.Unschedulable {
		t.Fatalf("tainted=%v unschedulable=%v", tainted(n), n.Spec.Unschedulable)
	}
}

// The cache that lags: it has not yet seen any NodeRepair this controller wrote.
// The limit must hold anyway, because it is not counted from there.
func TestStaleCache(t *testing.T) {
	w := newWorld(t, 4)
	w.ctl.Client = interceptor.NewClient(w.ctl.Client.(client.WithWatch), interceptor.Funcs{
		List: func(ctx context.Context, c client.WithWatch, l client.ObjectList, opts ...client.ListOption) error {
			if _, ok := l.(*v1.NodeRepairList); ok {
				return nil
			}
			return c.List(ctx, l, opts...)
		},
	})
	w.signal("n0", true)
	w.signal("n1", true)
	w.now = w.now.Add(time.Minute)
	w.run(6)
	w.report()
}
