// Package repair decides when a node is taken out of service, how many may be
// out at once, and when one may return.
package repair

import (
	"context"
	"errors"
	"fmt"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

const (
	PoolLabel  = "repair.bookstore.example/pool"      // only labelled nodes are watched
	TaintKey   = "repair.bookstore.example/repairing" // ours, and only ours
	Annotation = "repair.bookstore.example/repair"    // which NodeRepair holds the node
)

type Config struct {
	Condition      corev1.NodeConditionType // the node condition that means "bad"
	Hold           time.Duration            // how long it must stay True
	MaxOut         intstr.IntOrString       // nodes of a pool out at once: N or "P%"
	BreakerPercent int                      // stop above this share turning bad; 0 is off
	Window         time.Duration            // "turning bad" means within this
	DrainTimeout   time.Duration
	RepairTimeout  time.Duration
	TestTimeout    time.Duration
	Poll           time.Duration
	Namespace      string // where the acceptance Jobs run
}

// Check refuses a window that would blind the breaker. A node is admitted only
// once Hold has passed, so the breaker looks back over Window minus Hold.
func (c Config) Check() error {
	if c.Window < c.Hold+time.Minute {
		return errors.New("--window must be at least a minute longer than --hold")
	}
	return nil
}

// Reconciler works on one node at a time. It must run with one worker and one
// leader: the limit is a read followed by a write, and two of them at once
// would both pass it.
type Reconciler struct {
	client.Client               // writes, and the cache that wakes us
	Live          client.Reader // every decision reads the API server, not the cache
	Service       Service
	Cfg           Config
	Now           func() time.Time
}

// Reconcile is called with a node's name. A node has at most one repair that is
// not Returned; NeedsPerson therefore blocks a new one until a person deletes it.
func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	var node corev1.Node
	if err := r.Live.Get(ctx, client.ObjectKey{Name: req.Name}, &node); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	pool := node.Labels[PoolLabel]
	if pool == "" {
		return ctrl.Result{}, nil
	}
	var all v1.NodeRepairList
	if err := r.Live.List(ctx, &all); err != nil {
		return ctrl.Result{}, err
	}
	for i := range all.Items {
		rep := &all.Items[i]
		if rep.Spec.NodeName == node.Name && rep.Status.Phase != v1.Returned {
			return r.step(ctx, &node, rep)
		}
	}
	return r.detect(ctx, &node, pool)
}

// detect opens a repair once the condition has been True for the hold time. The
// hold is measured from lastTransitionTime, which a flapping signal keeps
// resetting, and which survives a restart of this controller.
func (r *Reconciler) detect(ctx context.Context, node *corev1.Node, pool string) (ctrl.Result, error) {
	c := condition(node, r.Cfg.Condition)
	if c == nil || c.Status != corev1.ConditionTrue || c.LastTransitionTime.IsZero() {
		return ctrl.Result{}, nil
	}
	if left := r.Cfg.Hold - r.Now().Sub(c.LastTransitionTime.Time); left > 0 {
		return ctrl.Result{RequeueAfter: left}, nil
	}
	// The name is made from the incident, so a second create of it fails.
	rep := &v1.NodeRepair{
		ObjectMeta: metav1.ObjectMeta{Name: fmt.Sprintf("%s-%d", node.Name, c.LastTransitionTime.Unix())},
		Spec:       v1.Spec{NodeName: node.Name, Pool: pool},
	}
	if err := r.Create(ctx, rep); err != nil && !apierrors.IsAlreadyExists(err) {
		return ctrl.Result{}, err
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, nil
}

func (r *Reconciler) step(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	switch p := rep.Status.Phase; p {
	case "", v1.Suspected:
		return r.takeOut(ctx, node, rep)
	case v1.NeedsPerson:
		return ctrl.Result{}, nil
	case v1.Tested:
		return r.giveBack(ctx, node, rep)
	default:
		if !tainted(node) {
			return r.move(ctx, rep, v1.NeedsPerson, "TaintRemoved", "someone removed the taint during "+string(p))
		}
		switch p {
		case v1.Cordoned:
			return r.drain(ctx, node, rep)
		case v1.Drained:
			return r.requestRepair(ctx, node, rep)
		default:
			return r.test(ctx, node, rep)
		}
	}
}

// takeOut is the one decision that costs capacity. The node is patched first and
// the phase written second: if we die between the two, the taint itself says
// this node was already admitted.
func (r *Reconciler) takeOut(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	if tainted(node) {
		return r.move(ctx, rep, v1.Cordoned, "", "")
	}
	// spec.unschedulable is one boolean with no owner. This controller never
	// writes it, and leaves a node that someone else cordoned alone.
	if node.Spec.Unschedulable {
		return r.wait(ctx, rep, "Cordoned", "someone else cordoned the node")
	}
	var nodes corev1.NodeList
	if err := r.Live.List(ctx, &nodes, client.MatchingLabels{PoolLabel: rep.Spec.Pool}); err != nil {
		return ctrl.Result{}, err
	}
	if bad, open := r.breaker(nodes.Items); open {
		return r.move(ctx, rep, v1.NeedsPerson, "BreakerOpen",
			fmt.Sprintf("%d of %d nodes turned bad within %s; check the detector", bad, len(nodes.Items), r.Cfg.Window))
	}
	max, err := r.maxOut(len(nodes.Items))
	if err != nil {
		return ctrl.Result{}, err
	}
	others, err := r.othersOut(ctx, rep, nodes.Items)
	if err != nil {
		return ctrl.Result{}, err
	}
	if others+1 > max {
		return r.wait(ctx, rep, "Limit", fmt.Sprintf("%d other nodes of pool %s are out; the limit is %d", others, rep.Spec.Pool, max))
	}
	if err := r.patchNode(ctx, node, func(n *corev1.Node) {
		n.Spec.Taints = append(n.Spec.Taints, corev1.Taint{Key: TaintKey, Value: "true", Effect: corev1.TaintEffectNoSchedule})
		if n.Annotations == nil {
			n.Annotations = map[string]string{}
		}
		n.Annotations[Annotation] = rep.Name
	}); err != nil {
		return ctrl.Result{}, err
	}
	return r.move(ctx, rep, v1.Cordoned, "", "")
}

// giveBack is reached only after the acceptance Job passed.
func (r *Reconciler) giveBack(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	if tainted(node) {
		if c := condition(node, r.Cfg.Condition); c != nil && c.Status == corev1.ConditionTrue {
			if r.late(rep, r.Cfg.TestTimeout) {
				return r.move(ctx, rep, v1.NeedsPerson, "SignalStillBad", "the test passed but the condition stayed True")
			}
			return r.wait(ctx, rep, "Signal", "the test passed; the condition is still True")
		}
		if err := r.patchNode(ctx, node, func(n *corev1.Node) {
			var keep []corev1.Taint
			for _, t := range n.Spec.Taints {
				if t.Key != TaintKey {
					keep = append(keep, t)
				}
			}
			n.Spec.Taints = keep
			delete(n.Annotations, Annotation)
		}); err != nil {
			return ctrl.Result{}, err
		}
	}
	return r.move(ctx, rep, v1.Returned, "", "")
}

// patchNode sends a merge patch that carries the resourceVersion. spec.taints is
// an atomic list, so a patch replaces all of it: without the version check it
// could drop a taint that someone added a moment ago.
func (r *Reconciler) patchNode(ctx context.Context, node *corev1.Node, edit func(*corev1.Node)) error {
	before := node.DeepCopy()
	edit(node)
	return r.Patch(ctx, node, client.MergeFromWithOptions(before, client.MergeFromWithOptimisticLock{}),
		client.FieldOwner("node-repair"))
}

func (r *Reconciler) move(ctx context.Context, rep *v1.NodeRepair, to v1.Phase, reason, msg string) (ctrl.Result, error) {
	ctrl.LoggerFrom(ctx).Info("phase", "node", rep.Spec.NodeName, "from", rep.Status.Phase, "to", to, "reason", reason, "message", msg)
	now := metav1.NewTime(r.Now())
	rep.Status = v1.Status{Phase: to, Reason: reason, Message: msg, PhaseSince: &now}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, r.Status().Update(ctx, rep)
}

// wait records why the phase has not advanced, and writes only on a change.
func (r *Reconciler) wait(ctx context.Context, rep *v1.NodeRepair, reason, msg string) (ctrl.Result, error) {
	res := ctrl.Result{RequeueAfter: r.Cfg.Poll}
	if rep.Status.Reason == reason && rep.Status.Message == msg {
		return res, nil
	}
	if rep.Status.Phase == "" {
		rep.Status.Phase = v1.Suspected
	}
	rep.Status.Reason, rep.Status.Message = reason, msg
	return res, r.Status().Update(ctx, rep)
}

func (r *Reconciler) late(rep *v1.NodeRepair, limit time.Duration) bool {
	return rep.Status.PhaseSince != nil && r.Now().Sub(rep.Status.PhaseSince.Time) > limit
}

func condition(n *corev1.Node, t corev1.NodeConditionType) *corev1.NodeCondition {
	for i := range n.Status.Conditions {
		if n.Status.Conditions[i].Type == t {
			return &n.Status.Conditions[i]
		}
	}
	return nil
}

func tainted(n *corev1.Node) bool {
	for _, t := range n.Spec.Taints {
		if t.Key == TaintKey {
			return true
		}
	}
	return false
}
