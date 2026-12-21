package bucket

import (
	"context"
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/tools/events"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	"bookstore.example/external-controller/internal/cloud"
	"bookstore.example/external-controller/internal/fakecloud"
)

var (
	ctx = context.Background()
	c   client.Client // talks to a real API server (envtest) directly, no cache
)

// TestMain starts a real kube-apiserver and etcd (envtest, no kubelet) and
// installs the CRD. The tests call Reconcile themselves, in a loop, so each
// pass is one step they can look at; the cloud is the fake API in-process.
func TestMain(m *testing.M) {
	env := &envtest.Environment{CRDDirectoryPaths: []string{"../../deploy/crd.yaml"}, ErrorIfCRDPathMissing: true}
	cfg, err := env.Start()
	if err != nil {
		fmt.Println("envtest:", err)
		os.Exit(2)
	}
	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = AddToScheme(scheme)
	c, _ = client.New(cfg, client.Options{Scheme: scheme})
	code := m.Run()
	_ = env.Stop()
	os.Exit(code)
}

type env struct {
	t   *testing.T
	ns  string
	srv *fakecloud.Server
	r   *Reconciler
	rec *events.FakeRecorder
}

func newEnv(t *testing.T, cfg fakecloud.Config) *env {
	t.Helper()
	n := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{GenerateName: "t-"}}
	if err := c.Create(ctx, n); err != nil {
		t.Fatal(err)
	}
	srv := fakecloud.New("lab", cfg, nil)
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	tf := filepath.Join(t.TempDir(), "token")
	_ = os.WriteFile(tf, []byte("lab\n"), 0o600)
	rec := events.NewFakeRecorder(1000)
	return &env{t: t, ns: n.Name, srv: srv, rec: rec, r: &Reconciler{
		Client: c, Cloud: &cloud.Client{BaseURL: ts.URL, TokenFile: tf}, Recorder: rec,
		Poll: 20 * time.Millisecond, Resync: 40 * time.Millisecond, Propagation: 10 * time.Second,
		Idempotent: true, Backoff: true, NaiveRetry: 10 * time.Millisecond,
		BackoffBase: 10 * time.Millisecond, BackoffMax: 80 * time.Millisecond}}
}

func (e *env) key(name string) ctrl.Request {
	return reconcile.Request{NamespacedName: types.NamespacedName{Namespace: e.ns, Name: name}}
}

func (e *env) make(name string, mod func(*CloudBucket)) {
	e.t.Helper()
	cb := &CloudBucket{ObjectMeta: metav1.ObjectMeta{Namespace: e.ns, Name: name}, Spec: CloudBucketSpec{RetentionDays: 30}}
	if mod != nil {
		mod(cb)
	}
	if err := c.Create(ctx, cb); err != nil {
		e.t.Fatal(err)
	}
}

func (e *env) get(name string) *CloudBucket {
	var cb CloudBucket
	if err := c.Get(ctx, e.key(name).NamespacedName, &cb); err != nil {
		if apierrors.IsNotFound(err) {
			return nil
		}
		e.t.Fatal(err)
	}
	return &cb
}

func (e *env) step(name string) (ctrl.Result, error) { return e.r.Reconcile(ctx, e.key(name)) }

// until reconciles in a loop, waiting as the controller's queue would, until
// ok holds. A nil CloudBucket means the object is gone. It returns the number
// of passes it took.
func (e *env) until(name string, ok func(*CloudBucket) bool) int {
	e.t.Helper()
	for n, end := 1, time.Now().Add(20*time.Second); time.Now().Before(end); n++ {
		res, err := e.step(name)
		if cb := e.get(name); ok(cb) {
			return n
		}
		d := 15 * time.Millisecond
		if err == nil && res.RequeueAfter > 0 && res.RequeueAfter < d {
			d = res.RequeueAfter
		}
		time.Sleep(d)
	}
	e.t.Fatalf("%s did not get there; status %+v", name, e.get(name))
	return 0
}

func ready(cb *CloudBucket) bool {
	return cb != nil && meta.IsStatusConditionTrue(cb.Status.Conditions, CondReady)
}
func gone(cb *CloudBucket) bool { return cb == nil }

func cond(cb *CloudBucket, typ string) string {
	c := meta.FindStatusCondition(cb.Status.Conditions, typ)
	if c == nil {
		return typ + "=none"
	}
	return fmt.Sprintf("%s=%s(%s)", typ, c.Status, c.Reason)
}

// reasons lists the events recorded so far as "Reason xN", in order of first use.
func (e *env) reasons() string {
	var order []string
	count := map[string]int{}
	for done := false; !done; {
		select {
		case ev := <-e.rec.Events:
			f := strings.Fields(ev)
			if count[f[1]]++; count[f[1]] == 1 {
				order = append(order, f[1])
			}
		default:
			done = true
		}
	}
	var out []string
	for _, r := range order {
		out = append(out, fmt.Sprintf("%s x%d", r, count[r]))
	}
	return strings.Join(out, ", ")
}

func (e *env) ids() string {
	var s []string
	for _, b := range e.srv.Buckets() {
		s = append(s, b.ID)
	}
	return fmt.Sprintf("%d in the cloud %v", len(s), s)
}

func TestCreateReachesReadyThroughTheOperation(t *testing.T) {
	e := newEnv(t, fakecloud.Config{OpDelay: 150 * time.Millisecond, ReadLag: 300 * time.Millisecond})
	e.make("books", nil)
	e.step("books") // adds the finalizer and asks the cloud for a bucket
	cb := e.get("books")
	t.Logf("after one pass: externalID=%s operationID=%s %s, finalizers %v", cb.Status.ExternalID, cb.Status.OperationID, cond(cb, CondReady), cb.Finalizers)
	if cb.Status.ExternalID == "" || len(cb.Finalizers) != 1 {
		t.Fatal("the ID must be in status, and the finalizer on, after the first pass")
	}
	lagged := false
	n := e.until("books", func(cb *CloudBucket) bool {
		if m := meta.FindStatusCondition(cb.Status.Conditions, CondReady); m != nil && strings.Contains(m.Message, "not readable yet") {
			lagged = true
		}
		return ready(cb)
	})
	cb, st := e.get("books"), e.srv.Stats()
	t.Logf("Ready after %d more passes: %s %s, observedGeneration %d == generation %d", n, cond(cb, CondReady), cond(cb, CondSync), cb.Status.ObservedGeneration, cb.Generation)
	t.Logf("the read lagged the create and the controller waited (did not recreate): %v; creates sent: %d; events: %s", lagged, st.Creates, e.reasons())
	if !lagged || st.Creates != 1 || cb.Status.ObservedGeneration != cb.Generation {
		t.Fatal("the create did not go through the operation")
	}
}

func TestCrashBetweenCreateAndStatusWrite(t *testing.T) {
	for _, withKey := range []bool{false, true} {
		name := map[bool]string{false: "no key", true: "with key"}[withKey]
		t.Run(name, func(t *testing.T) {
			// The lag is longer than the test: a list by tag cannot see the first bucket.
			e := newEnv(t, fakecloud.Config{OpDelay: 50 * time.Millisecond, ReadLag: time.Minute})
			e.r.Idempotent = withKey
			killed := false
			e.r.AfterCreate = func() error {
				if !killed {
					killed = true
					return errors.New("the process was killed here")
				}
				return nil
			}
			e.make("dup", func(cb *CloudBucket) { cb.Spec.AdoptExisting = true })
			_, err := e.step("dup")
			t.Logf("%s: pass 1 ended after the create was accepted: %v; status externalID=%q; %s", name, err, e.get("dup").Status.ExternalID, e.ids())
			e.step("dup") // the restarted controller: lists by tag, sees nothing, creates again
			st := e.srv.Stats()
			t.Logf("%s: after the restart: creates=%d replays=%d, status externalID=%s; %s", name, st.Creates, st.Replays, e.get("dup").Status.ExternalID, e.ids())
			if withKey && (len(e.srv.Buckets()) != 1 || st.Replays != 1) {
				t.Fatal("with a key the second create must be a replay")
			}
			if !withKey && len(e.srv.Buckets()) != 2 {
				t.Fatal("without a key the second create makes a second bucket")
			}
		})
	}
}

func TestAdoptByTag(t *testing.T) {
	e := newEnv(t, fakecloud.Config{})
	mine := e.srv.Seed("legacy", 45, map[string]string{OwnerTag: e.ns + "/legacy"})
	e.srv.Seed("not-mine", 45, map[string]string{OwnerTag: "other/legacy"})
	e.make("legacy", func(cb *CloudBucket) { cb.Spec.RetentionDays, cb.Spec.AdoptExisting = 45, true })
	e.until("legacy", ready)
	cb, st := e.get("legacy"), e.srv.Stats()
	t.Logf("adopted %s (the bucket tagged %s=%s/legacy); creates sent: %d; %s; events: %s", cb.Status.ExternalID, OwnerTag, e.ns, st.Creates, e.ids(), e.reasons())
	if cb.Status.ExternalID != mine || st.Creates != 0 {
		t.Fatal("the controller must adopt the bucket tagged for it, and create nothing")
	}
}

func TestTwoBucketsWithTheTagAreNotGuessed(t *testing.T) {
	e := newEnv(t, fakecloud.Config{})
	e.srv.Seed("a", 30, map[string]string{OwnerTag: e.ns + "/twice"})
	e.srv.Seed("b", 30, map[string]string{OwnerTag: e.ns + "/twice"})
	e.make("twice", func(cb *CloudBucket) { cb.Spec.AdoptExisting = true })
	e.step("twice")
	e.step("twice")
	cb := e.get("twice")
	t.Logf("two buckets carry the tag: %s %s, externalID=%q, creates sent: %d", cond(cb, CondSync), cond(cb, CondReady), cb.Status.ExternalID, e.srv.Stats().Creates)
	if cb.Status.ExternalID != "" || e.srv.Stats().Creates != 0 {
		t.Fatal("the controller must not pick one")
	}
}

func TestDeletionPolicy(t *testing.T) {
	e := newEnv(t, fakecloud.Config{OpDelay: 50 * time.Millisecond})
	e.make("del", nil)
	e.make("orph", func(cb *CloudBucket) { cb.Spec.DeletionPolicy = Orphan })
	e.until("del", ready)
	e.until("orph", ready)
	t.Logf("both Ready; %s", e.ids())
	for _, n := range []string{"del", "orph"} {
		_ = c.Delete(ctx, e.get(n))
		k := e.until(n, gone)
		t.Logf("%s deleted: the CloudBucket is gone after %d passes; %s", n, k, e.ids())
	}
	left := e.srv.Buckets()
	t.Logf("what is left in the cloud: %s, tags %v; events: %s", left[0].ID, left[0].Tags, e.reasons())
	if len(left) != 1 || left[0].Tags[OwnerTag] != e.ns+"/orph" {
		t.Fatal("Delete must remove the bucket and Orphan must leave it")
	}
}

func TestDeleteWaitsForTheAPI(t *testing.T) {
	e := newEnv(t, fakecloud.Config{OpDelay: 50 * time.Millisecond})
	e.make("held", nil)
	e.until("held", ready)
	e.srv.SetConfig(fakecloud.Config{OpDelay: 50 * time.Millisecond, Down: true})
	_ = c.Delete(ctx, e.get("held"))
	errs := 0
	for range 5 {
		if _, err := e.step("held"); err != nil {
			errs++
		}
	}
	cb := e.get("held")
	t.Logf("API down, CloudBucket deleted: %d of 5 passes failed, deletionTimestamp set: %v, finalizers %v, %s %s", errs, cb.DeletionTimestamp != nil, cb.Finalizers, cond(cb, CondSync), cond(cb, CondReady))
	if cb == nil || len(cb.Finalizers) != 1 || errs != 5 {
		t.Fatal("the finalizer must hold while the API is down")
	}
	e.srv.SetConfig(fakecloud.Config{OpDelay: 50 * time.Millisecond})
	k := e.until("held", gone)
	t.Logf("API back: the CloudBucket is gone after %d passes; %s; events: %s", k, e.ids(), e.reasons())
	if len(e.srv.Buckets()) != 0 {
		t.Fatal("the bucket must be deleted once the API answers")
	}
}

func TestDeleteDuringTheReadLag(t *testing.T) {
	e := newEnv(t, fakecloud.Config{OpDelay: 50 * time.Millisecond, ReadLag: 300 * time.Millisecond})
	e.make("early", nil)
	e.step("early")
	_ = c.Delete(ctx, e.get("early"))
	e.step("early")
	cb := e.get("early")
	t.Logf("deleted while unreadable: the DELETE got 404, the finalizer stays (%v), %s", cb.Finalizers, cond(cb, CondReady))
	e.until("early", gone)
	t.Logf("gone after the lag; %s", e.ids())
	if len(e.srv.Buckets()) != 0 {
		t.Fatal("a 404 inside the read lag must not leak the bucket")
	}
}

func TestRateLimitedCreateBacksOff(t *testing.T) {
	e := newEnv(t, fakecloud.Config{RatePerSec: 0.5, Burst: 1})
	e.make("busy", nil)
	_, err := e.step("busy") // the burst pays for the create
	_, err2 := e.step("busy")
	cb := e.get("busy")
	t.Logf("pass 1: %v; pass 2 (poll): returned an error for the work queue: %v", err, err2)
	t.Logf("%s", cond(cb, CondSync)+": "+meta.FindStatusCondition(cb.Status.Conditions, CondSync).Message)
	e.r.Backoff = false
	res, err3 := e.step("busy")
	t.Logf("with Backoff off the same 429 returns RequeueAfter %s and no error (%v)", res.RequeueAfter, err3)
	if err != nil || !cloud.IsRateLimited(errors.Unwrap(err2)) || res.RequeueAfter != e.r.NaiveRetry || err3 != nil {
		t.Fatal("429 handling")
	}
}

func TestBackoffGrowsPerItemAndForgets(t *testing.T) {
	e := newEnv(t, fakecloud.Config{})
	e.r.BackoffBase, e.r.BackoffMax = 100*time.Millisecond, time.Second
	lim, a, b := e.r.RateLimiter(), e.key("a"), e.key("b")
	var waits []string
	for i := range 6 {
		d := lim.When(a)
		want := min(100*time.Millisecond<<i, time.Second)
		if d < want/2 || d > want {
			t.Fatalf("wait %d is %s, want between half of %s and the whole", i, d, want)
		}
		waits = append(waits, d.Round(time.Millisecond).String())
	}
	first := lim.When(b)
	t.Logf("item a failing 6 times waits %v (base 100ms, doubling, cap 1s, spread between half and the whole)", waits)
	lim.Forget(a)
	t.Logf("item b's first wait is independent: %s; after Forget item a has %d failures on record, b has %d", first.Round(time.Millisecond), lim.NumRequeues(a), lim.NumRequeues(b))
	if lim.NumRequeues(a) != 0 || lim.NumRequeues(b) != 1 {
		t.Fatal("per-item state")
	}
}

func TestExternalDeleteByPolicy(t *testing.T) {
	e := newEnv(t, fakecloud.Config{OpDelay: 30 * time.Millisecond})
	e.make("recreate", func(cb *CloudBucket) { cb.Spec.OnExternalDelete = Recreate })
	e.make("report", nil)
	e.until("recreate", ready)
	e.until("report", ready)
	oldA, oldB := e.get("recreate").Status.ExternalID, e.get("report").Status.ExternalID
	e.srv.Remove(oldA)
	e.srv.Remove(oldB)
	t.Logf("both buckets removed behind the controller's back (%s, %s); %s", oldA, oldB, e.ids())
	e.until("recreate", func(cb *CloudBucket) bool { return ready(cb) && cb.Status.ExternalID != oldA })
	e.until("report", func(cb *CloudBucket) bool {
		return cb.Status.ExternalID != "" && !ready(cb) && cond(cb, CondReady) == "Ready=False(ExternalResourceMissing)"
	})
	a, b, st := e.get("recreate"), e.get("report"), e.srv.Stats()
	t.Logf("Recreate: %s -> %s, incarnation %d, %s", oldA, a.Status.ExternalID, a.Status.Incarnation, cond(a, CondReady))
	t.Logf("Report: still %s, %s %s, left alone; creates sent in all: %d (3 means the recreate made a new bucket, not a replay of the old key)", b.Status.ExternalID, cond(b, CondReady), cond(b, CondSync), st.Creates)
	t.Logf("events: %s", e.reasons())
	if st.Creates != 3 || a.Status.Incarnation != 1 || len(e.srv.Buckets()) != 1 {
		t.Fatal("policy")
	}
}

func TestDriftIsCorrectedOnResync(t *testing.T) {
	e := newEnv(t, fakecloud.Config{})
	e.make("drift", nil)
	e.until("drift", ready)
	id := e.get("drift").Status.ExternalID
	e.srv.SetRetention(id, 1)
	t.Logf("someone set retentionDays to 1 on %s; spec says 30", id)
	e.until("drift", func(*CloudBucket) bool { return e.srv.Buckets()[0].RetentionDays == 30 })
	t.Logf("after the next resync pass: retentionDays %d again", e.srv.Buckets()[0].RetentionDays)
	cb := e.get("drift")
	cb.Spec.RetentionDays = 60
	_ = c.Update(ctx, cb)
	e.until("drift", func(*CloudBucket) bool { return e.srv.Buckets()[0].RetentionDays == 60 })
	cb = e.get("drift")
	t.Logf("a spec edit to 60 is applied too; observedGeneration %d == generation %d; events: %s", cb.Status.ObservedGeneration, cb.Generation, e.reasons())
}
