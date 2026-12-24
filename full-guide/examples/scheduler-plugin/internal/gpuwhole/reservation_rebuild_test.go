//go:build rebuild

package gpuwhole

// Rebuild it. A node labelled gpu.bookstore.example/reserved-for=<namespace>
// accepts GPU Pods of that namespace only, and a Pod it turned away wakes when
// the reservation is removed or handed to its namespace.

import (
	"context"
	"testing"

	"k8s.io/klog/v2/ktesting"
	fwk "k8s.io/kube-scheduler/framework"
	"k8s.io/kubernetes/pkg/scheduler/framework"
)

func reserved(team string) map[string]string {
	m := map[string]string{BurnInLabel: BurnInPassed}
	if team != "" {
		m["gpu.bookstore.example/reserved-for"] = team
	}
	return m
}

func TestReservationFilter(t *testing.T) {
	for _, tc := range []struct {
		name, team, want string
		ok               bool
	}{
		{"not reserved", "", "1", true},
		{"reserved for the Pod's namespace", "team-a", "1", true},
		{"reserved for another namespace", "team-b", "1", false},
		{"Pod without GPUs", "team-b", "", true},
	} {
		n := framework.NewNodeInfo()
		n.SetNode(gpuNode("n", "8", reserved(tc.team)))
		status := (&Plugin{}).Filter(context.Background(), framework.NewCycleState(), gpuPod("p", tc.want), n)
		if status.IsSuccess() != tc.ok {
			t.Errorf("%s: got %v, want success=%v", tc.name, status, tc.ok)
		}
	}
}

func TestReservationHint(t *testing.T) {
	logger, _ := ktesting.NewTestContext(t)
	for _, tc := range []struct {
		name, from, to string
		want           fwk.QueueingHint
	}{
		{"reservation removed", "team-b", "", fwk.Queue},
		{"handed to the Pod's namespace", "team-b", "team-a", fwk.Queue},
		{"handed to a third namespace", "team-b", "team-c", fwk.QueueSkip},
		{"taken away from others", "", "team-b", fwk.QueueSkip},
	} {
		got, err := (&Plugin{}).afterNodeChange(logger, gpuPod("p", "1"),
			gpuNode("n", "8", reserved(tc.from)), gpuNode("n", "8", reserved(tc.to)))
		if err != nil || got != tc.want {
			t.Errorf("%s: got %v, %v; want %v", tc.name, got, err, tc.want)
		}
	}
}
