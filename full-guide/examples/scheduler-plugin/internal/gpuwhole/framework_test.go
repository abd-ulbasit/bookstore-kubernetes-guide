package gpuwhole

import (
	"testing"

	"k8s.io/klog/v2/ktesting"
	fwk "k8s.io/kube-scheduler/framework"
	"k8s.io/kubernetes/pkg/scheduler/framework"
	"k8s.io/kubernetes/pkg/scheduler/framework/plugins/defaultbinder"
	"k8s.io/kubernetes/pkg/scheduler/framework/plugins/queuesort"
	frameworkruntime "k8s.io/kubernetes/pkg/scheduler/framework/runtime"
	"k8s.io/kubernetes/pkg/scheduler/metrics"
	tf "k8s.io/kubernetes/pkg/scheduler/testing/framework"
)

// The plugin inside the real framework: PreScore, Score, NormalizeScore and the
// weight, run the way the scheduler runs them.
func TestInFramework(t *testing.T) {
	_, ctx := ktesting.NewTestContext(t)
	metrics.Register() // the framework records metrics; the scheduler registers them at start
	f, err := tf.NewFramework(ctx, []tf.RegisterPluginFunc{
		tf.RegisterQueueSortPlugin(queuesort.Name, queuesort.New),
		tf.RegisterBindPlugin(defaultbinder.Name, defaultbinder.New),
		tf.RegisterPluginAsExtensions(Name, New, "PreScore"),
		tf.RegisterScorePlugin(Name, New, 3),
	}, "gpu-scheduler", frameworkruntime.WithSnapshotSharedLister(nil))
	if err != nil {
		t.Fatal(err)
	}
	pod, state := gpuPod("new", "2"), framework.NewCycleState()
	nodes := []fwk.NodeInfo{inUse("in-use", "8", "4"), inUse("empty", "8", "")}
	if status := f.RunPreScorePlugins(ctx, state, pod, nodes); !status.IsSuccess() {
		t.Fatal(status)
	}
	got, status := f.RunScorePlugins(ctx, state, pod, nodes)
	if !status.IsSuccess() {
		t.Fatal(status)
	}
	total := map[string]int64{}
	for _, n := range got {
		total[n.Name] = n.TotalScore
	}
	if total["in-use"] != 300 || total["empty"] != 0 {
		t.Errorf("want in-use=300 (100 x weight 3) and empty=0, got %v", total)
	}
}
