package shelf

import (
	"context"
	"fmt"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
	metav1ac "k8s.io/client-go/applyconfigurations/meta/v1"
	"k8s.io/client-go/util/retry"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/predicate"
)

const (
	finalizer  = "lab.bookstore.example/receipt"
	fieldOwner = "shelf-controller"
)

// Reconciler makes one ConfigMap per Shelf. Reconcile is level-triggered: it
// reads the whole desired state each time and writes only what differs.
type Reconciler struct {
	client.Client
	APIReader client.Reader // uncached: used where a stale read would be wrong
	Workers   int
}

func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		Named("shelf").
		// Status writes do not change metadata.generation, so this predicate
		// stops the controller from waking itself with its own status updates.
		For(&Shelf{}, builder.WithPredicates(predicate.GenerationChangedPredicate{})).
		Owns(&corev1.ConfigMap{}).
		WithOptions(controller.Options{MaxConcurrentReconciles: max(r.Workers, 1)}).
		Complete(r)
}

func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	var s Shelf
	if err := r.Get(ctx, req.NamespacedName, &s); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err) // gone: nothing to do
	}
	if !s.DeletionTimestamp.IsZero() {
		return ctrl.Result{}, r.finalize(ctx, &s)
	}
	if !controllerutil.ContainsFinalizer(&s, finalizer) {
		base := s.DeepCopy()
		controllerutil.AddFinalizer(&s, finalizer)
		if err := r.Patch(ctx, &s, client.MergeFrom(base)); err != nil {
			return ctrl.Result{}, err
		}
	}

	isbn, found, err := r.inputs(ctx, &s)
	if err != nil {
		return ctrl.Result{}, err // the workqueue retries with exponential backoff
	}
	if !found {
		msg := fmt.Sprintf("Secret %q does not exist yet", s.Spec.IsbnSecret)
		return secretMissing(), r.setReady(ctx, &s, metav1.ConditionFalse, "SecretMissing", msg, "")
	}

	// Server-side apply: the controller sends the whole object it owns, under
	// one field manager, and forces ownership of those fields.
	name := s.Name + "-shelf"
	cm := corev1ac.ConfigMap(name, s.Namespace).
		WithLabels(map[string]string{"app.kubernetes.io/managed-by": fieldOwner}).
		WithOwnerReferences(metav1ac.OwnerReference().
			WithAPIVersion(GroupVersion.String()).WithKind("Shelf").
			WithName(s.Name).WithUID(s.UID).
			WithController(true).WithBlockOwnerDeletion(true)).
		WithData(render(&s, isbn))
	if err := r.Apply(ctx, cm, client.FieldOwner(fieldOwner), client.ForceOwnership); err != nil {
		return ctrl.Result{}, err
	}
	return ctrl.Result{}, r.setReady(ctx, &s, metav1.ConditionTrue, "Reconciled", "ConfigMap is current", name)
}

// setReady writes status. It reads the live object (not the cache) inside the
// retry, so a 409 Conflict is cured by the next attempt, and it writes nothing
// when status already says the same.
func (r *Reconciler) setReady(ctx context.Context, s *Shelf, st metav1.ConditionStatus, reason, msg, cm string) error {
	return retry.RetryOnConflict(retry.DefaultRetry, func() error {
		var cur Shelf
		if err := r.APIReader.Get(ctx, client.ObjectKeyFromObject(s), &cur); err != nil {
			return err
		}
		want := cur.Status.DeepCopy()
		want.ObservedGeneration = cur.Generation
		want.ConfigMapName = cm
		meta.SetStatusCondition(&want.Conditions, metav1.Condition{
			Type: "Ready", Status: st, Reason: reason, Message: msg, ObservedGeneration: cur.Generation,
		})
		if equality.Semantic.DeepEqual(&cur.Status, want) {
			return nil
		}
		cur.Status = *want
		return r.Status().Update(ctx, &cur)
	})
}

// finalize runs once before the Shelf disappears. The ConfigMap needs no
// cleanup (its owner reference lets the garbage collector remove it); the
// receipt stands for work that no owner reference can do, such as deleting
// something outside the cluster.
func (r *Reconciler) finalize(ctx context.Context, s *Shelf) error {
	if !controllerutil.ContainsFinalizer(s, finalizer) {
		return nil
	}
	receipt := corev1ac.ConfigMap(s.Name+"-receipt", s.Namespace).
		WithData(map[string]string{"deleted": s.Name, "uid": string(s.UID)})
	if err := r.Apply(ctx, receipt, client.FieldOwner(fieldOwner), client.ForceOwnership); err != nil {
		return err
	}
	base := s.DeepCopy()
	controllerutil.RemoveFinalizer(s, finalizer)
	return r.Patch(ctx, s, client.MergeFrom(base))
}

var _ runtime.Object = &Shelf{}
