package repair

import (
	"context"
	"errors"
	"sort"
	"strings"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

// drain asks for evictions until the node is empty or the deadline passes. It
// never deletes a Pod: an eviction that a PodDisruptionBudget refuses stays
// refused, and after the deadline the decision belongs to a person.
func (r *Reconciler) drain(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	var pods corev1.PodList
	if err := r.Live.List(ctx, &pods, client.MatchingFields{"spec.nodeName": node.Name}); err != nil {
		return ctrl.Result{}, err
	}
	var left []corev1.Pod
	for _, p := range pods.Items {
		if !stays(&p) {
			left = append(left, p)
		}
	}
	if len(left) == 0 {
		return r.move(ctx, rep, v1.Drained, "", "")
	}
	if r.late(rep, r.Cfg.DrainTimeout) {
		var names []string
		for _, p := range left {
			names = append(names, p.Namespace+"/"+p.Name)
		}
		sort.Strings(names)
		return r.move(ctx, rep, v1.NeedsPerson, "DrainTimeout", "still on the node: "+strings.Join(names, ", "))
	}
	// One Pod's error must not keep the Pods after it from being asked.
	var errs []error
	for i := range left {
		p := &left[i]
		// A Pod with no controller would be gone for good, so it is not ours to
		// evict. It holds the drain open until a person deals with it.
		if p.DeletionTimestamp != nil || metav1.GetControllerOf(p) == nil {
			continue
		}
		err := r.SubResource("eviction").Create(ctx, p, &policyv1.Eviction{})
		// 429 is the budget saying not now; the next pass asks again.
		if err != nil && !apierrors.IsTooManyRequests(err) && !apierrors.IsNotFound(err) {
			errs = append(errs, err)
		}
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, errors.Join(errs...)
}

// stays reports the Pods this drain leaves behind: DaemonSet and mirror Pods, as
// kubectl drain does with --ignore-daemonsets, and finished Pods, which kubectl
// drain would remove.
func stays(p *corev1.Pod) bool {
	if o := metav1.GetControllerOf(p); o != nil && o.Kind == "DaemonSet" {
		return true
	}
	if _, mirror := p.Annotations[corev1.MirrorPodAnnotationKey]; mirror {
		return true
	}
	return p.Status.Phase == corev1.PodSucceeded || p.Status.Phase == corev1.PodFailed
}
