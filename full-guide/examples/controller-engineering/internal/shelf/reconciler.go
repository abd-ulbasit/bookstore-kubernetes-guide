package shelf

import (
	"context"
	"fmt"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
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

	// InputLabel opts a Secret in. The controller reads a Secret only when it
	// carries this label with the value "true"; a Shelf can name any Secret in
	// its namespace, so naming one is not permission to read it.
	InputLabel = "lab.bookstore.example/shelf-input"
	// receiptLabel marks a receipt with the UID of the Shelf it is for.
	receiptLabel = "lab.bookstore.example/receipt-for"
)

// inputState says what inputs found.
type inputState int

const (
	inputsOK      inputState = iota // the data was read
	inputsMissing                   // the Secret does not exist (yet)
	inputsRefused                   // the Secret exists but has not opted in
)

// Reconciler makes one ConfigMap per Shelf. Reconcile is level-triggered: it
// reads the whole desired state each time and writes only what differs.
type Reconciler struct {
	client.Client
	APIReader client.Reader // uncached: used where a stale read would be wrong
	Workers   int
	// RetryAfter is how long a Shelf that is refused waits before the next
	// pass. Zero means 30 seconds.
	RetryAfter time.Duration
}

func (r *Reconciler) retryAfter() time.Duration {
	if r.RetryAfter > 0 {
		return r.RetryAfter
	}
	return 30 * time.Second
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

	isbn, state, err := r.inputs(ctx, &s)
	if err != nil {
		return ctrl.Result{}, err // the workqueue retries with exponential backoff
	}
	switch state {
	case inputsMissing:
		msg := fmt.Sprintf("Secret %q does not exist yet", s.Spec.IsbnSecret)
		return secretMissing(), r.setReady(ctx, &s, metav1.ConditionFalse, "SecretMissing", msg, "")
	case inputsRefused:
		// Say nothing about the Secret's data, and write nothing from it.
		msg := fmt.Sprintf("Secret %q does not carry the label %s=\"true\", so the controller does not read it",
			s.Spec.IsbnSecret, InputLabel)
		return ctrl.Result{RequeueAfter: r.retryAfter()}, r.setReady(ctx, &s, metav1.ConditionFalse, "SecretNotAllowed", msg, "")
	}

	name := s.Name + "-shelf"
	conflict, err := r.writeConfigMap(ctx, &s, name, render(&s, isbn))
	if err != nil {
		return ctrl.Result{}, err
	}
	if conflict {
		msg := fmt.Sprintf("ConfigMap %q already exists and this Shelf does not control it, so the controller leaves it alone", name)
		return ctrl.Result{RequeueAfter: r.retryAfter()}, r.setReady(ctx, &s, metav1.ConditionFalse, "ConfigMapConflict", msg, "")
	}
	return ctrl.Result{}, r.setReady(ctx, &s, metav1.ConditionTrue, "Reconciled", "ConfigMap is current", name)
}

// writeConfigMap makes the Shelf's ConfigMap. It writes only to a ConfigMap
// that does not exist yet or that this Shelf already controls, and reports
// conflict for any other. The read is uncached: a cache that is behind would
// show "not found" for a ConfigMap that is already there.
//
//   - Absent: Create, which the API server refuses with AlreadyExists if the
//     name was taken since the read. Nothing is taken over.
//   - Ours: server-side apply with ForceOwnership, carrying the
//     resourceVersion that was read. If the object changed since, the write
//     fails with 409 and the next pass reads again, so a ConfigMap deleted
//     and replaced by someone else's cannot be written to by mistake.
func (r *Reconciler) writeConfigMap(ctx context.Context, s *Shelf, name string, data map[string]string) (conflict bool, err error) {
	owner := metav1.NewControllerRef(s, GroupVersion.WithKind("Shelf"))
	labels := map[string]string{"app.kubernetes.io/managed-by": fieldOwner}
	var existing corev1.ConfigMap
	err = r.APIReader.Get(ctx, client.ObjectKey{Namespace: s.Namespace, Name: name}, &existing)
	switch {
	case apierrors.IsNotFound(err):
		cm := &corev1.ConfigMap{
			ObjectMeta: metav1.ObjectMeta{Namespace: s.Namespace, Name: name, Labels: labels,
				OwnerReferences: []metav1.OwnerReference{*owner}},
			Data: data,
		}
		return false, r.Create(ctx, cm, client.FieldOwner(fieldOwner))
	case err != nil:
		return false, err
	case !metav1.IsControlledBy(&existing, s):
		return true, nil
	}
	// Server-side apply: the controller sends the whole object it owns, under
	// one field manager, and forces ownership of those fields.
	cm := corev1ac.ConfigMap(name, s.Namespace).
		WithResourceVersion(existing.ResourceVersion).
		WithLabels(labels).
		WithOwnerReferences(metav1ac.OwnerReference().
			WithAPIVersion(owner.APIVersion).WithKind(owner.Kind).
			WithName(owner.Name).WithUID(owner.UID).
			WithController(true).WithBlockOwnerDeletion(true)).
		WithData(data)
	return false, r.Apply(ctx, cm, client.FieldOwner(fieldOwner), client.ForceOwnership)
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
//
// The receipt gets a generated name and a label with the Shelf's UID, so it
// can never collide with a ConfigMap someone else made, and a pass that
// already wrote it is recognised by the label and writes nothing more. The
// finalizer is removed whether or not the name a person would guess is taken.
//
// Two limits, both accepted here because the receipt is a lab marker. If the
// namespace is terminating, the API server refuses every create in it, so no
// receipt is written and the finalizer is removed anyway: the namespace and
// the receipt would go together. And the label is free text: anyone who can
// create ConfigMaps and read the Shelf's UID can put a ConfigMap with this
// label in the namespace, and then no receipt is written. A receipt that
// stands for real work needs a record that only the controller can write.
func (r *Reconciler) finalize(ctx context.Context, s *Shelf) error {
	if !controllerutil.ContainsFinalizer(s, finalizer) {
		return nil
	}
	var done corev1.ConfigMapList
	if err := r.APIReader.List(ctx, &done, client.InNamespace(s.Namespace),
		client.MatchingLabels{receiptLabel: string(s.UID)}); err != nil {
		return err
	}
	if len(done.Items) == 0 {
		receipt := &corev1.ConfigMap{
			ObjectMeta: metav1.ObjectMeta{Namespace: s.Namespace, GenerateName: s.Name + "-receipt-",
				Labels: map[string]string{receiptLabel: string(s.UID)}},
			Data: map[string]string{"deleted": s.Name, "uid": string(s.UID)},
		}
		// A terminating namespace refuses the create, and a Shelf that
		// waited for it would never be deleted.
		if err := r.Create(ctx, receipt, client.FieldOwner(fieldOwner)); err != nil && !namespaceTerminating(err) {
			return err
		}
	}
	base := s.DeepCopy()
	controllerutil.RemoveFinalizer(s, finalizer)
	return r.Patch(ctx, s, client.MergeFrom(base))
}

// namespaceTerminating reports whether the API server refused a create
// because its namespace is being deleted.
func namespaceTerminating(err error) bool {
	return apierrors.IsForbidden(err) && apierrors.HasStatusCause(err, corev1.NamespaceTerminatingCause)
}

var _ runtime.Object = &Shelf{}
