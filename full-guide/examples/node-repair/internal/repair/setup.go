package repair

import (
	"context"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

// SetupWithManager watches Nodes and NodeRepairs; both are keyed by node name.
// Jobs and Pods are not watched: the Poll interval covers them.
func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	toNode := func(_ context.Context, o client.Object) []reconcile.Request {
		rep, ok := o.(*v1.NodeRepair)
		if !ok {
			return nil
		}
		return []reconcile.Request{{NamespacedName: types.NamespacedName{Name: rep.Spec.NodeName}}}
	}
	return ctrl.NewControllerManagedBy(mgr).
		Named("node-repair").
		For(&corev1.Node{}).
		Watches(&v1.NodeRepair{}, handler.EnqueueRequestsFromMapFunc(toNode)).
		WithOptions(controller.Options{MaxConcurrentReconciles: 1}).
		Complete(r)
}

// Uncached lists what the manager must never cache, to keep rights and memory small.
func Uncached() []client.Object {
	return []client.Object{&corev1.Pod{}, &batchv1.Job{}, &corev1.ConfigMap{}}
}
