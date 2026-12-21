package bucket

import (
	"context"
	"errors"
	"fmt"
	"math/rand/v2"
	"sync"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/tools/events"
	"k8s.io/client-go/util/workqueue"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/predicate"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	"bookstore.example/external-controller/internal/cloud"
)

// Reconciler keeps one cloud bucket per CloudBucket. The cloud is slow,
// eventually consistent and rate limited, so every pass makes at most one
// call that changes it, and writes what it learned to status before the next.
type Reconciler struct {
	client.Client
	Cloud       *cloud.Client
	Recorder    events.EventRecorder
	Poll        time.Duration // between checks while something is in flight
	Resync      time.Duration // between checks of a settled bucket: drift is found this often
	Propagation time.Duration // how long a new bucket may stay unreadable before it counts as missing
	Idempotent  bool          // send an Idempotency-Key on create
	Backoff     bool          // on 429 return an error, so the work queue's rate limiter spaces the retry
	NaiveRetry  time.Duration // with Backoff off: retry after this, which is what hammering looks like
	Workers     int
	BackoffBase time.Duration
	BackoffMax  time.Duration
	AfterCreate func() error // a hook between the create and the status write: the lab kills the process here
}

func owner(cb *CloudBucket) string { return cb.Namespace + "/" + cb.Name }

func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	r.Recorder = mgr.GetEventRecorder("cloudbucket-controller")
	return ctrl.NewControllerManagedBy(mgr).
		Named("cloudbucket").
		For(&CloudBucket{}, builder.WithPredicates(predicate.GenerationChangedPredicate{})).
		WithOptions(controller.Options{MaxConcurrentReconciles: max(r.Workers, 1), RateLimiter: r.RateLimiter()}).
		Complete(r)
}

// RateLimiter is the per-item exponential backoff of the work queue with
// jitter. Each failing CloudBucket waits twice as long as the last time, up to
// BackoffMax, and the wait is spread between half and the whole so that buckets that
// failed together do not come back together.
func (r *Reconciler) RateLimiter() workqueue.TypedRateLimiter[reconcile.Request] {
	return &jittered{inner: workqueue.NewTypedItemExponentialFailureRateLimiter[reconcile.Request](r.BackoffBase, r.BackoffMax)}
}

type jittered struct {
	inner workqueue.TypedRateLimiter[reconcile.Request]
	mu    sync.Mutex
	rng   *rand.Rand
}

func (j *jittered) When(item reconcile.Request) time.Duration {
	d := j.inner.When(item)
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.rng == nil {
		j.rng = rand.New(rand.NewPCG(7, 11))
	}
	return time.Duration(float64(d) * (0.5 + 0.5*j.rng.Float64()))
}
func (j *jittered) Forget(item reconcile.Request)          { j.inner.Forget(item) }
func (j *jittered) NumRequeues(item reconcile.Request) int { return j.inner.NumRequeues(item) }

func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	var cb CloudBucket
	if err := r.Get(ctx, req.NamespacedName, &cb); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	if !cb.DeletionTimestamp.IsZero() {
		return r.finalize(ctx, &cb)
	}
	// The finalizer goes on before anything is created, so a delete that
	// arrives at any later moment still passes through finalize.
	if !controllerutil.ContainsFinalizer(&cb, Finalizer) {
		base := cb.DeepCopy()
		controllerutil.AddFinalizer(&cb, Finalizer)
		if err := r.Patch(ctx, &cb, client.MergeFrom(base)); err != nil {
			return ctrl.Result{}, err
		}
	}
	base := cb.DeepCopy()
	res, err := r.sync(ctx, &cb)
	if serr := r.save(ctx, &cb, base); serr != nil {
		return ctrl.Result{}, errors.Join(err, serr)
	}
	return res, err
}

func (r *Reconciler) save(ctx context.Context, cb, base *CloudBucket) error {
	if equality.Semantic.DeepEqual(base.Status, cb.Status) {
		return nil
	}
	return r.Status().Patch(ctx, cb, client.MergeFrom(base))
}

func (r *Reconciler) set(cb *CloudBucket, typ string, s metav1.ConditionStatus, reason, msg string, a ...any) {
	meta.SetStatusCondition(&cb.Status.Conditions, metav1.Condition{
		Type: typ, Status: s, Reason: reason, Message: fmt.Sprintf(msg, a...), ObservedGeneration: cb.Generation})
}

func (r *Reconciler) event(cb *CloudBucket, typ, reason, msg string, a ...any) {
	if r.Recorder != nil {
		r.Recorder.Eventf(cb, nil, typ, reason, "Reconcile", msg, a...)
	}
}

func (r *Reconciler) sync(ctx context.Context, cb *CloudBucket) (ctrl.Result, error) {
	st := &cb.Status
	if st.ExternalID == "" {
		if cb.Spec.AdoptExisting {
			// Adoption by tag. The list reads like any other read, so it can
			// miss a bucket that was just created: it never replaces the key.
			found, err := r.Cloud.FindByTag(ctx, OwnerTag, owner(cb))
			if err != nil {
				return r.cloudErr(cb, "listing buckets by tag", err)
			}
			switch {
			case len(found) > 1:
				r.set(cb, CondSync, metav1.ConditionFalse, "AmbiguousAdoption", "%d buckets carry the tag %s=%s; the controller will not guess", len(found), OwnerTag, owner(cb))
				r.set(cb, CondReady, metav1.ConditionFalse, "AmbiguousAdoption", "waiting for a person to remove all but one")
				r.event(cb, corev1.EventTypeWarning, "AmbiguousAdoption", "%d buckets carry the tag %s=%s", len(found), OwnerTag, owner(cb))
				return ctrl.Result{RequeueAfter: r.Resync}, nil
			case len(found) == 1:
				st.ExternalID, st.Observed = found[0].ID, true
				r.set(cb, CondSync, metav1.ConditionTrue, "Adopted", "bucket %s carries the tag %s=%s", found[0].ID, OwnerTag, owner(cb))
				r.event(cb, corev1.EventTypeNormal, "Adopted", "adopted existing bucket %s by its tag", found[0].ID)
				return ctrl.Result{RequeueAfter: r.Poll}, nil
			}
		}
		return r.create(ctx, cb)
	}

	if st.OperationID != "" {
		done, err := r.Cloud.OperationDone(ctx, st.OperationID)
		if err != nil {
			return r.cloudErr(cb, "polling operation "+st.OperationID, err)
		}
		if !done {
			r.set(cb, CondReady, metav1.ConditionFalse, "Creating", "operation %s is not done", st.OperationID)
			return ctrl.Result{RequeueAfter: r.Poll}, nil
		}
		st.OperationID = ""
	}

	b, err := r.Cloud.GetBucket(ctx, st.ExternalID)
	switch {
	case cloud.IsNotFound(err):
		if !st.Observed && st.AcceptedAt != nil && time.Since(st.AcceptedAt.Time) < r.Propagation {
			// Never seen yet, so this is the read lagging the write, not a delete.
			r.set(cb, CondReady, metav1.ConditionFalse, "Creating", "bucket %s is not readable yet (reads lag writes)", st.ExternalID)
			return ctrl.Result{RequeueAfter: r.Poll}, nil
		}
		return r.missing(cb)
	case err != nil:
		return r.cloudErr(cb, "reading bucket "+st.ExternalID, err)
	}
	st.Observed = true
	if b.State != "available" {
		r.set(cb, CondReady, metav1.ConditionFalse, "Creating", "bucket %s is %s", b.ID, b.State)
		return ctrl.Result{RequeueAfter: r.Poll}, nil
	}
	if b.RetentionDays != cb.Spec.RetentionDays {
		if err := r.Cloud.SetRetention(ctx, b.ID, cb.Spec.RetentionDays); err != nil {
			return r.cloudErr(cb, "updating bucket "+b.ID, err)
		}
		if st.ObservedGeneration == cb.Generation {
			r.event(cb, corev1.EventTypeWarning, "DriftCorrected", "retentionDays was %d in the cloud, set back to %d", b.RetentionDays, cb.Spec.RetentionDays)
		} else {
			r.event(cb, corev1.EventTypeNormal, "Updated", "retentionDays %d -> %d", b.RetentionDays, cb.Spec.RetentionDays)
		}
	}
	if !meta.IsStatusConditionTrue(st.Conditions, CondReady) {
		r.event(cb, corev1.EventTypeNormal, "Ready", "bucket %s is available", b.ID)
	}
	st.RetentionDays, st.ObservedGeneration = cb.Spec.RetentionDays, cb.Generation
	r.set(cb, CondReady, metav1.ConditionTrue, "Available", "bucket %s is available", b.ID)
	r.set(cb, CondSync, metav1.ConditionTrue, "InSync", "the cloud matches the spec")
	return ctrl.Result{RequeueAfter: r.Resync}, nil
}

func (r *Reconciler) create(ctx context.Context, cb *CloudBucket) (ctrl.Result, error) {
	key := ""
	if r.Idempotent {
		// The same CloudBucket and incarnation always make the same key, so a
		// repeat after a crash is a replay, not a second bucket.
		key = fmt.Sprintf("%s-%d", cb.UID, cb.Status.Incarnation)
	}
	acc, err := r.Cloud.CreateBucket(ctx, key, cb.Name, cb.Spec.RetentionDays, map[string]string{OwnerTag: owner(cb)})
	if err != nil {
		return r.cloudErr(cb, "creating the bucket", err)
	}
	// Nothing may sit between the create and the status write except a crash.
	if r.AfterCreate != nil {
		if err := r.AfterCreate(); err != nil {
			return ctrl.Result{}, err
		}
	}
	now := metav1.Now()
	cb.Status.ExternalID, cb.Status.OperationID, cb.Status.AcceptedAt = acc.ResourceID, acc.Operation, &now
	r.set(cb, CondReady, metav1.ConditionFalse, "Creating", "operation %s accepted", acc.Operation)
	r.set(cb, CondSync, metav1.ConditionTrue, "Accepted", "the cloud accepted the create")
	r.event(cb, corev1.EventTypeNormal, "Created", "asked the cloud for a bucket: %s, operation %s", acc.ResourceID, acc.Operation)
	return ctrl.Result{RequeueAfter: r.Poll}, nil
}

// missing handles a bucket that was seen and is now gone.
func (r *Reconciler) missing(cb *CloudBucket) (ctrl.Result, error) {
	st := &cb.Status
	if cb.Spec.OnExternalDelete == Recreate {
		r.event(cb, corev1.EventTypeWarning, "ExternalResourceMissing", "bucket %s is gone from the cloud; policy Recreate", st.ExternalID)
		st.ExternalID, st.OperationID, st.Observed, st.AcceptedAt = "", "", false, nil
		st.Incarnation++ // a new incarnation gets a new idempotency key
		r.set(cb, CondReady, metav1.ConditionFalse, "Recreating", "the bucket was deleted outside the cluster")
		return ctrl.Result{RequeueAfter: r.Poll}, nil
	}
	r.set(cb, CondReady, metav1.ConditionFalse, "ExternalResourceMissing", "bucket %s is gone from the cloud; policy Report, so it stays gone", st.ExternalID)
	r.set(cb, CondSync, metav1.ConditionFalse, "ExternalResourceMissing", "someone deleted bucket %s outside the cluster", st.ExternalID)
	r.event(cb, corev1.EventTypeWarning, "ExternalResourceMissing", "bucket %s is gone from the cloud; policy Report", st.ExternalID)
	return ctrl.Result{RequeueAfter: r.Resync}, nil
}

// cloudErr turns a failed call into a condition, an event and a retry. A 429
// returns an error with Backoff on, and the work queue's rate limiter decides
// the wait; with it off the retry is almost immediate.
func (r *Reconciler) cloudErr(cb *CloudBucket, what string, err error) (ctrl.Result, error) {
	reason := "CloudError"
	if cloud.IsRateLimited(err) {
		reason = "RateLimited"
	}
	r.set(cb, CondSync, metav1.ConditionFalse, reason, "%s: %v", what, err)
	r.event(cb, corev1.EventTypeWarning, reason, "%s: %v", what, err)
	if reason == "RateLimited" && !r.Backoff {
		return ctrl.Result{RequeueAfter: r.NaiveRetry}, nil
	}
	return ctrl.Result{}, fmt.Errorf("%s: %w", what, err)
}

func (r *Reconciler) finalize(ctx context.Context, cb *CloudBucket) (ctrl.Result, error) {
	if !controllerutil.ContainsFinalizer(cb, Finalizer) {
		return ctrl.Result{}, nil
	}
	st, base := &cb.Status, cb.DeepCopy()
	if id := st.ExternalID; id != "" && cb.Spec.DeletionPolicy != Orphan {
		err := r.Cloud.DeleteBucket(ctx, id)
		if cloud.IsNotFound(err) && !st.Observed && st.AcceptedAt != nil && time.Since(st.AcceptedAt.Time) < r.Propagation {
			// Not readable yet is not the same as gone: ask again.
			r.set(cb, CondReady, metav1.ConditionFalse, "Deleting", "bucket %s is not readable yet; asking again", id)
			_ = r.save(ctx, cb, base)
			return ctrl.Result{RequeueAfter: r.Poll}, nil
		}
		if err != nil && !cloud.IsNotFound(err) {
			r.set(cb, CondSync, metav1.ConditionFalse, "DeleteFailed", "%v", err)
			r.set(cb, CondReady, metav1.ConditionFalse, "Deleting", "the finalizer stays until the cloud confirms")
			r.event(cb, corev1.EventTypeWarning, "DeleteFailed", "deleting bucket %s: %v", id, err)
			_ = r.save(ctx, cb, base)
			return ctrl.Result{}, fmt.Errorf("deleting bucket %s: %w", id, err)
		}
		if err == nil {
			st.Observed = true // the cloud accepted a delete, so it could read the bucket
		}
		if _, err := r.Cloud.GetBucket(ctx, id); err == nil {
			r.set(cb, CondReady, metav1.ConditionFalse, "Deleting", "bucket %s is being deleted", id)
			_ = r.save(ctx, cb, base)
			return ctrl.Result{RequeueAfter: r.Poll}, nil
		} else if !cloud.IsNotFound(err) {
			return ctrl.Result{}, fmt.Errorf("reading bucket %s: %w", id, err)
		}
		r.event(cb, corev1.EventTypeNormal, "Deleted", "bucket %s is gone from the cloud", id)
	} else if id != "" {
		r.event(cb, corev1.EventTypeNormal, "Orphaned", "policy Orphan: bucket %s stays in the cloud, with its owner tag", id)
	}
	patch := cb.DeepCopy()
	controllerutil.RemoveFinalizer(cb, Finalizer)
	return ctrl.Result{}, client.IgnoreNotFound(r.Patch(ctx, cb, client.MergeFrom(patch)))
}
