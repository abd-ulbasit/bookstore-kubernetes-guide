package repair

import (
	"context"
	"strings"
	"testing"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/intstr"
	ctrl "sigs.k8s.io/controller-runtime"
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

// The cache that lags: it has seen no NodeRepair this controller wrote, and no
// taint. The limit must hold anyway, because nothing is decided from there.
func TestStaleCache(t *testing.T) {
	w := newWorld(t, 4)
	w.signal("n0", true)
	w.signal("n1", true)
	old := w.nodes()
	w.ctl.Client = interceptor.NewClient(w.ctl.Client.(client.WithWatch), interceptor.Funcs{
		List: func(ctx context.Context, c client.WithWatch, l client.ObjectList, opts ...client.ListOption) error {
			switch l := l.(type) {
			case *v1.NodeRepairList:
				return nil
			case *corev1.NodeList:
				l.Items = old
				return nil
			}
			return c.List(ctx, l, opts...)
		},
	})
	w.now = w.now.Add(time.Minute)
	w.run(6)
	w.report()
	for node, want := range map[string]string{"n0": "Repaired/", "n1": "Suspected/Limit"} {
		w.is(node, want)
	}
}

func (w *world) is(node, want string) {
	w.t.Helper()
	if p, reason := w.phase(node); string(p)+"/"+reason != want {
		w.t.Fatalf("%s: %s/%s, want %s", node, p, reason, want)
	}
}

// admit turns n0 bad and runs until the controller has done what it can.
func (w *world) admit() {
	w.signal("n0", true)
	w.now = w.now.Add(time.Minute)
	w.run(6)
}

// later lets every deadline pass.
func (w *world) later() {
	w.now = w.now.Add(2 * time.Hour)
	w.run(2)
}

func (w *world) taint(name, key string) {
	n := w.node(name)
	n.Spec.Taints = append(n.Spec.Taints, corev1.Taint{Key: key, Effect: corev1.TaintEffectNoSchedule})
	must(w.t, w.base.Update(context.Background(), n))
}

func (w *world) has(name, key string) bool {
	for _, t := range w.node(name).Spec.Taints {
		if t.Key == key {
			return true
		}
	}
	return false
}

func (w *world) exists(p *corev1.Pod) bool {
	return w.base.Get(context.Background(), client.ObjectKeyFromObject(p), &corev1.Pod{}) == nil
}

// answers is a repair service that always says the same.
type answers State

func (a answers) Repair(context.Context, string, string) (State, error) { return State(a), nil }

func TestSomeoneElsesTaintSurvives(t *testing.T) {
	w := newWorld(t, 3)
	w.taint("n0", "example.com/theirs")
	w.admit()
	w.signal("n0", false)
	w.finishJobs(true)
	w.run(5)
	if tainted(w.node("n0")) || !w.has("n0", "example.com/theirs") {
		t.Fatalf("taints: %v", w.node("n0").Spec.Taints)
	}
}

func TestStops(t *testing.T) {
	for _, c := range []struct {
		name string
		pods []client.Object
		do   func(*world)
		want string
	}{
		{name: "the test passed, the signal stays", want: "Tested/Signal",
			do: func(w *world) { w.admit(); w.finishJobs(true); w.run(3) }},
		{name: "and stays too long", want: "NeedsPerson/SignalStillBad",
			do: func(w *world) { w.admit(); w.finishJobs(true); w.run(3); w.later() }},
		{name: "someone removes the taint", pods: []client.Object{bare("bare", "n0")}, want: "NeedsPerson/TaintRemoved",
			do: func(w *world) {
				w.admit()
				n := w.node("n0")
				n.Spec.Taints = nil
				must(w.t, w.base.Update(context.Background(), n))
				w.run(2)
			}},
		{name: "the repair is late", want: "NeedsPerson/RepairTimeout",
			do: func(w *world) { w.ctl.Service = answers(Running); w.admit(); w.later() }},
		{name: "the repair fails", want: "NeedsPerson/RepairFailed",
			do: func(w *world) { w.ctl.Service = answers(Failed); w.admit() }},
		{name: "the test never ends", want: "NeedsPerson/TestTimeout",
			do: func(w *world) { w.admit(); w.later() }},
		{name: "a node that is not Ready has a place", want: "Suspected/Limit",
			do: func(w *world) {
				n := w.node("n1")
				n.Status.Conditions[0].Status = corev1.ConditionFalse
				must(w.t, w.base.Status().Update(context.Background(), n))
				w.admit()
			}},
	} {
		t.Run(c.name, func(t *testing.T) {
			w := newWorld(t, 3, c.pods...)
			c.do(w)
			w.is("n0", c.want)
		})
	}
}

// One bad node of two is over the share, and is still only one node.
func TestOneNodeNeverTripsTheBreaker(t *testing.T) {
	w := newWorld(t, 2)
	w.cfg.BreakerPercent = 30
	w.start()
	w.admit()
	w.is("n0", "Repaired/")
}

func TestBarePodHoldsTheDrain(t *testing.T) {
	p := bare("bare", "n0")
	w := newWorld(t, 3, p)
	w.admit()
	w.run(70)
	w.is("n0", "NeedsPerson/DrainTimeout")
	if !w.exists(p) {
		t.Fatal("a Pod with no controller was evicted")
	}
}

func TestPodsThatStay(t *testing.T) {
	daemon, mirror, done := pod("daemon", "n0"), bare("mirror", "n0"), pod("done", "n0")
	daemon.OwnerReferences[0].Kind = "DaemonSet"
	mirror.Annotations = map[string]string{corev1.MirrorPodAnnotationKey: "x"}
	done.Status.Phase = corev1.PodSucceeded
	w := newWorld(t, 3, daemon, mirror, done)
	w.admit()
	w.is("n0", "Repaired/")
	for _, p := range []*corev1.Pod{daemon, mirror, done} {
		if !w.exists(p) {
			t.Errorf("%s was evicted", p.Name)
		}
	}
}

// An eviction that fails for one Pod does not stop the others being asked.
func TestOneFailedEvictionDoesNotStopTheRest(t *testing.T) {
	w := newWorld(t, 3, pod("a", "n0"), pod("b", "n0"))
	asked := map[string]bool{}
	w.ctl.Client = interceptor.NewClient(w.ctl.Client.(client.WithWatch), interceptor.Funcs{
		SubResourceCreate: func(_ context.Context, _ client.Client, _ string, o, _ client.Object, _ ...client.SubResourceCreateOption) error {
			asked[o.GetName()] = true
			return apierrors.NewInternalError(errDead)
		},
	})
	w.signal("n0", true)
	w.now = w.now.Add(time.Minute)
	for range 4 {
		_, _ = w.ctl.Reconcile(context.Background(), ctrl.Request{NamespacedName: types.NamespacedName{Name: "n0"}})
	}
	if !asked["a"] || !asked["b"] {
		t.Fatalf("asked: %v", asked)
	}
}

func TestASecondIncidentIsTestedAgain(t *testing.T) {
	w := newWorld(t, 3)
	w.admit()
	w.signal("n0", false)
	w.finishJobs(true)
	w.run(5)
	w.admit()
	w.is("n0", "Repaired/")
	var jobs batchv1.JobList
	must(t, w.base.List(context.Background(), &jobs))
	if len(jobs.Items) != 2 {
		t.Fatalf("%d Jobs, want 2", len(jobs.Items))
	}
	w.report()
}

// A taint added between our read and our patch: the patch must be refused.
func TestPatchDoesNotDropANewTaint(t *testing.T) {
	w := newWorld(t, 3)
	w.ctl.Client = interceptor.NewClient(w.ctl.Client.(client.WithWatch), interceptor.Funcs{
		Patch: func(ctx context.Context, c client.WithWatch, o client.Object, p client.Patch, opts ...client.PatchOption) error {
			w.taint("n0", "example.com/theirs")
			return c.Patch(ctx, o, p, opts...)
		},
	})
	w.signal("n0", true)
	w.now = w.now.Add(time.Minute)
	req := ctrl.Request{NamespacedName: types.NamespacedName{Name: "n0"}}
	_, err := w.ctl.Reconcile(context.Background(), req) // opens the NodeRepair
	must(t, err)
	if _, err = w.ctl.Reconcile(context.Background(), req); !apierrors.IsConflict(err) {
		t.Fatalf("want a conflict, got %v", err)
	}
	if !w.has("n0", "example.com/theirs") {
		t.Fatal("their taint was dropped")
	}
}

func TestWindowMustOutlastTheHold(t *testing.T) {
	for window, ok := range map[time.Duration]bool{30 * time.Second: false, 89 * time.Second: false, 90 * time.Second: true} {
		if err := (Config{Hold: 30 * time.Second, Window: window}).Check(); (err == nil) != ok {
			t.Errorf("window %s: %v", window, err)
		}
	}
}

// bare is a Pod with no controller.
func bare(name, node string) *corev1.Pod {
	return &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "apps"}, Spec: corev1.PodSpec{NodeName: node}}
}
