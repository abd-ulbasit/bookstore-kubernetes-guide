// Package gpuwhole is a scheduler plugin that keeps whole GPU nodes whole.
//
// Small GPU Pods that land on an untouched node leave a few GPUs free on it,
// and a Pod that needs the whole node then has nowhere to go. The plugin does
// two things:
//
//   - Filter rejects a GPU Pod on a node that has not passed burn-in.
//   - Score prefers a node that already runs GPU work, and among those the one
//     with the fewest GPUs left over. An untouched node is used last.
package gpuwhole

import (
	"context"

	v1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime"
	resourcehelper "k8s.io/component-helpers/resource"
	fwk "k8s.io/kube-scheduler/framework"
)

const (
	// Name is the plugin's name in a KubeSchedulerConfiguration.
	Name = "GPUWholeNode"
	// GPU is the extended resource the plugin counts.
	GPU v1.ResourceName = "nvidia.com/gpu"
	// BurnInLabel marks a node that passed its burn-in test. Whatever brings a
	// node into service sets it to BurnInPassed.
	BurnInLabel  = "gpu.bookstore.example/burn-in"
	BurnInPassed = "passed"
)

// Plugin holds no state: everything it decides on comes from the Pod and the
// node, so it is safe for the scheduler's parallel Filter and Score calls.
type Plugin struct{}

// The assertions make the compiler check each extension point. Without them a
// wrong signature would silently drop the plugin from that point.
var (
	_ fwk.FilterPlugin      = &Plugin{}
	_ fwk.PreScorePlugin    = &Plugin{}
	_ fwk.ScorePlugin       = &Plugin{}
	_ fwk.ScoreExtensions   = &Plugin{}
	_ fwk.EnqueueExtensions = &Plugin{}
)

// New is the plugin factory the scheduler calls once per profile.
func New(context.Context, runtime.Object, fwk.Handle) (fwk.Plugin, error) {
	return &Plugin{}, nil
}

func (*Plugin) Name() string { return Name }

// gpus is the number of GPUs a Pod asks for, counted the way the scheduler
// counts requests (init containers, sidecars and Pod overhead included).
func gpus(pod *v1.Pod) int64 {
	q := resourcehelper.PodRequests(pod, resourcehelper.PodResourcesOptions{})[GPU]
	return q.Value()
}

// admit says why the node may not run the Pod, or "" when it may. Filter and
// the queueing hint both call it, so they cannot disagree.
func admit(pod *v1.Pod, node *v1.Node) string {
	if gpus(pod) == 0 {
		return ""
	}
	if node.Labels[BurnInLabel] != BurnInPassed {
		return "node has not passed GPU burn-in"
	}
	return ""
}

// Filter rejects nodes that admit refuses.
func (*Plugin) Filter(_ context.Context, _ fwk.CycleState, pod *v1.Pod, nodeInfo fwk.NodeInfo) *fwk.Status {
	if reason := admit(pod, nodeInfo.Node()); reason != "" {
		// Unresolvable: evicting Pods from this node would not help, so
		// preemption must not try.
		return fwk.NewStatus(fwk.UnschedulableAndUnresolvable, reason)
	}
	return nil
}
