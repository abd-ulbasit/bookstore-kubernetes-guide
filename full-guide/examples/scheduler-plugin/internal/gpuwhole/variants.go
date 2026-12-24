package gpuwhole

// The three wrong ways to requeue, kept for the lab. Each is the real Filter
// behind a different registration. Do not copy them.

import (
	"context"
	"errors"

	v1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/klog/v2"
	fwk "k8s.io/kube-scheduler/framework"
	frameworkruntime "k8s.io/kubernetes/pkg/scheduler/framework/runtime"
)

var errNotNode = errors.New("event object is not a Node")

const (
	// NameNoEvents implements EnqueueExtensions and returns no event.
	NameNoEvents = "GPUWholeNodeNoEvents"
	// NameSkips registers the right events with a hint that is wrong.
	NameSkips = "GPUWholeNodeSkips"
	// NameNoInterface does not implement EnqueueExtensions at all.
	NameNoInterface = "GPUWholeNodeNoInterface"
)

type noEvents struct{ *Plugin }

func (noEvents) Name() string { return NameNoEvents }

func (noEvents) EventsToRegister(context.Context) ([]fwk.ClusterEventWithHint, error) {
	return nil, nil
}

type skips struct{ *Plugin }

func (skips) Name() string { return NameSkips }

func (s skips) EventsToRegister(ctx context.Context) ([]fwk.ClusterEventWithHint, error) {
	events, err := s.Plugin.EventsToRegister(ctx)
	for i := range events {
		events[i].QueueingHintFn = onlyNewNodes
	}
	return events, err
}

// onlyNewNodes is a plausible mistake: it assumes capacity only ever arrives as
// a new node, and so skips the label update that the Pod is waiting for.
func onlyNewNodes(_ klog.Logger, _ *v1.Pod, oldObj, _ any) (fwk.QueueingHint, error) {
	if oldObj != nil {
		return fwk.QueueSkip, nil
	}
	return fwk.Queue, nil
}

// noInterface names its field instead of embedding it, so that Plugin's
// EventsToRegister is not promoted.
type noInterface struct{ p *Plugin }

func (noInterface) Name() string { return NameNoInterface }

func (n noInterface) Filter(ctx context.Context, state fwk.CycleState, pod *v1.Pod, nodeInfo fwk.NodeInfo) *fwk.Status {
	return n.p.Filter(ctx, state, pod, nodeInfo)
}

// Registry is every plugin name the scheduler binary knows.
func Registry() frameworkruntime.Registry {
	wrap := func(f func(*Plugin) fwk.Plugin) frameworkruntime.PluginFactory {
		return func(context.Context, runtime.Object, fwk.Handle) (fwk.Plugin, error) {
			return f(&Plugin{}), nil
		}
	}
	return frameworkruntime.Registry{
		Name:            New,
		NameNoEvents:    wrap(func(p *Plugin) fwk.Plugin { return noEvents{p} }),
		NameSkips:       wrap(func(p *Plugin) fwk.Plugin { return skips{p} }),
		NameNoInterface: wrap(func(p *Plugin) fwk.Plugin { return noInterface{p} }),
	}
}
