package gpuwhole

import (
	"context"

	v1 "k8s.io/api/core/v1"
	"k8s.io/klog/v2"
	fwk "k8s.io/kube-scheduler/framework"
)

// EventsToRegister names the cluster events that can change what Filter said.
// A Pod this plugin rejected waits until one of them arrives and the hint says
// Queue (or until the scheduler's five-minute flush).
//
// Filter reads node labels, so a new node and a changed label both matter. Pods
// leaving a node do not: Filter never looks at them.
func (p *Plugin) EventsToRegister(context.Context) ([]fwk.ClusterEventWithHint, error) {
	return []fwk.ClusterEventWithHint{{
		Event:          fwk.ClusterEvent{Resource: fwk.Node, ActionType: fwk.Add | fwk.UpdateNodeLabel},
		QueueingHintFn: p.afterNodeChange,
	}}, nil
}

// afterNodeChange says Queue only when the change turns a "no" into a "yes"
// for this Pod. oldObj is nil when the node was added.
func (*Plugin) afterNodeChange(logger klog.Logger, pod *v1.Pod, oldObj, newObj any) (fwk.QueueingHint, error) {
	node, ok := newObj.(*v1.Node)
	if !ok {
		// Returning Queue with the error errs towards one wasted attempt
		// rather than a Pod that nothing wakes.
		return fwk.Queue, errNotNode
	}
	if admit(pod, node) != "" {
		return fwk.QueueSkip, nil
	}
	if old, ok := oldObj.(*v1.Node); ok && old != nil && admit(pod, old) == "" {
		return fwk.QueueSkip, nil // it was already acceptable: not news
	}
	logger.V(4).Info("node became acceptable", "pod", klog.KObj(pod), "node", klog.KObj(node))
	return fwk.Queue, nil
}
