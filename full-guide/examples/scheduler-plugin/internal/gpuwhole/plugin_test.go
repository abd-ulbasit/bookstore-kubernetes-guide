package gpuwhole

import (
	"context"
	"testing"

	v1 "k8s.io/api/core/v1"
	"k8s.io/klog/v2/ktesting"
	fwk "k8s.io/kube-scheduler/framework"
	"k8s.io/kubernetes/pkg/scheduler/framework"
	st "k8s.io/kubernetes/pkg/scheduler/testing"
)

func gpuPod(name, want string) *v1.Pod {
	w := st.MakePod().Name(name).Namespace("team-a").UID(name)
	if want != "" {
		w = w.Req(map[v1.ResourceName]string{GPU: want})
	}
	return w.Obj()
}

func gpuNode(name, total string, labels map[string]string) *v1.Node {
	w := st.MakeNode().Name(name).Capacity(map[v1.ResourceName]string{GPU: total, "pods": "110"})
	for k, v := range labels {
		w = w.Label(k, v)
	}
	return w.Obj()
}

var passed = map[string]string{BurnInLabel: BurnInPassed}

// inUse is a node of total GPUs with used of them requested.
func inUse(name, total, used string) *framework.NodeInfo {
	var pods []*v1.Pod
	if used != "" {
		pods = append(pods, gpuPod("resident-"+name, used))
	}
	n := framework.NewNodeInfo(pods...)
	n.SetNode(gpuNode(name, total, passed))
	return n
}

func scores(t *testing.T, pod *v1.Pod, nodes ...*framework.NodeInfo) map[string]int64 {
	t.Helper()
	p, state := &Plugin{}, framework.NewCycleState()
	var infos []fwk.NodeInfo
	for _, n := range nodes {
		infos = append(infos, n)
	}
	if status := p.PreScore(context.Background(), state, pod, infos); !status.IsSuccess() {
		t.Fatalf("PreScore: %v", status)
	}
	var list fwk.NodeScoreList
	for _, n := range nodes {
		s, status := p.Score(context.Background(), state, pod, n)
		if !status.IsSuccess() {
			t.Fatalf("Score %s: %v", n.Node().Name, status)
		}
		list = append(list, fwk.NodeScore{Name: n.Node().Name, Score: s})
	}
	p.NormalizeScore(context.Background(), state, pod, list)
	out := map[string]int64{}
	for _, s := range list {
		out[s.Name] = s.Score
	}
	return out
}

func TestScorePrefersNodesInUseThenTightestFit(t *testing.T) {
	got := scores(t, gpuPod("new", "2"),
		inUse("tight", "8", "6"), // nothing left over
		inUse("roomy", "8", "1"), // 5 left over
		inUse("empty-small", "4", ""),
		inUse("empty-big", "8", ""))
	if got["tight"] != 100 || got["empty-big"] != 0 {
		t.Errorf("want tight=100 and empty-big=0, got %v", got)
	}
	if !(got["roomy"] > got["empty-small"] && got["empty-small"] > got["empty-big"]) {
		t.Errorf("want roomy > empty-small > empty-big, got %v", got)
	}
}

// NodeResourcesFit with MostAllocated ranks by the fraction in use, and would
// take the empty 4-GPU node (2/4) over the 8-GPU node that is in use (3/8).
func TestScoreKeepsSmallNodeWhole(t *testing.T) {
	got := scores(t, gpuPod("new", "2"), inUse("big-in-use", "8", "1"), inUse("small-empty", "4", ""))
	if got["big-in-use"] != 100 || got["small-empty"] != 0 {
		t.Errorf("want the node in use to win, got %v", got)
	}
}

func TestScoreTies(t *testing.T) {
	got := scores(t, gpuPod("new", "2"), inUse("a", "8", ""), inUse("b", "8", ""))
	if got["a"] != 100 || got["b"] != 100 {
		t.Errorf("want equal nodes to tie at 100, got %v", got)
	}
}

func TestPreScoreSkipsPodsWithoutGPUs(t *testing.T) {
	status := (&Plugin{}).PreScore(context.Background(), framework.NewCycleState(), gpuPod("cpu-only", ""), nil)
	if status.Code() != fwk.Skip {
		t.Errorf("got %v, want Skip", status)
	}
}

func TestFilter(t *testing.T) {
	for _, tc := range []struct {
		name   string
		want   string
		labels map[string]string
		ok     bool
	}{
		{"burn-in passed", "1", passed, true},
		{"no label", "1", nil, false},
		{"burn-in failed", "1", map[string]string{BurnInLabel: "failed"}, false},
		{"Pod without GPUs", "", nil, true},
	} {
		n := framework.NewNodeInfo()
		n.SetNode(gpuNode("n", "8", tc.labels))
		status := (&Plugin{}).Filter(context.Background(), framework.NewCycleState(), gpuPod("p", tc.want), n)
		if status.IsSuccess() != tc.ok {
			t.Errorf("%s: got %v, want success=%v", tc.name, status, tc.ok)
		}
		// Unschedulable alone would let preemption try the node.
		if !tc.ok && status.Code() != fwk.UnschedulableAndUnresolvable {
			t.Errorf("%s: code %v, want UnschedulableAndUnresolvable", tc.name, status.Code())
		}
	}
}

func TestQueueingHint(t *testing.T) {
	logger, _ := ktesting.NewTestContext(t)
	bare := gpuNode("n", "8", nil)
	ready := gpuNode("n", "8", passed)
	other := gpuNode("n", "8", map[string]string{"zone": "a"})
	for _, tc := range []struct {
		name     string
		old, new any
		want     fwk.QueueingHint
	}{
		{"node added and ready", nil, ready, fwk.Queue},
		{"node added, not ready", nil, bare, fwk.QueueSkip},
		{"label arrives", bare, ready, fwk.Queue},
		{"unrelated label", bare, other, fwk.QueueSkip},
		{"was ready already", ready, ready, fwk.QueueSkip},
		{"label removed", ready, bare, fwk.QueueSkip},
	} {
		action := fwk.UpdateNodeLabel
		if tc.old == nil {
			action = fwk.Add
		}
		got, err := registeredHint(t, action)(logger, gpuPod("p", "1"), tc.old, tc.new)
		if err != nil || got != tc.want {
			t.Errorf("%s: got %v, %v; want %v", tc.name, got, err, tc.want)
		}
	}
	if got, err := (&Plugin{}).afterNodeChange(logger, gpuPod("p", "1"), nil, "not a node"); err == nil || got != fwk.Queue {
		t.Errorf("wrong object type: got %v, %v; want Queue and an error", got, err)
	}
}

// registeredHint returns the hint the plugin registers for a Node action, so the
// table also fails when the event list or the wiring is wrong.
func registeredHint(t *testing.T, action fwk.ActionType) fwk.QueueingHintFn {
	t.Helper()
	events, err := (&Plugin{}).EventsToRegister(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range events {
		if e.Event.Resource == fwk.Node && e.Event.ActionType&action != 0 {
			return e.QueueingHintFn
		}
	}
	t.Fatalf("no Node event registered for action %v", action)
	return nil
}

// The wrong variants must stay wrong, or the lab measures nothing.
func TestVariants(t *testing.T) {
	logger, ctx := ktesting.NewTestContext(t)
	registry := Registry()
	build := func(name string) fwk.Plugin {
		p, err := registry[name](ctx, nil, nil)
		if err != nil || p.Name() != name {
			t.Fatalf("%s: built %v, %v", name, p, err)
		}
		return p
	}
	if events, _ := build(NameNoEvents).(fwk.EnqueueExtensions).EventsToRegister(ctx); len(events) != 0 {
		t.Errorf("%s registers %d events", NameNoEvents, len(events))
	}
	if _, ok := build(NameNoInterface).(fwk.EnqueueExtensions); ok {
		t.Errorf("%s implements EnqueueExtensions", NameNoInterface)
	}
	events, _ := build(NameSkips).(fwk.EnqueueExtensions).EventsToRegister(ctx)
	got, _ := events[0].QueueingHintFn(logger, gpuPod("p", "1"), gpuNode("n", "8", nil), gpuNode("n", "8", passed))
	if got != fwk.QueueSkip {
		t.Errorf("%s: a label update got %v, want QueueSkip", NameSkips, got)
	}
}
