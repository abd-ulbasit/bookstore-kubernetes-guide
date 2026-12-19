package shelf

import (
	"context"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/utils/ptr"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"
)

var (
	ctx       = context.Background()
	c         client.Client // talks to the API server directly
	cached    client.Client // the manager's cached client, read-your-writes on
	cachedOff client.Client // the same cache, read-your-writes off
)

// TestMain starts a real kube-apiserver and etcd (envtest, no kubelet and no
// nodes), installs the CRD, and runs the controller in this process.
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
	mgr, err := ctrl.NewManager(cfg, ctrl.Options{
		Scheme:  scheme,
		Metrics: metricsserver.Options{BindAddress: "0"},
		Client:  client.Options{Cache: &client.CacheOptions{EnableReadYourWritesConsistency: ptr.To(true)}},
	})
	if err != nil {
		fmt.Println("manager:", err)
		os.Exit(2)
	}
	if err := (&Reconciler{Client: mgr.GetClient(), APIReader: mgr.GetAPIReader(), RetryAfter: time.Second}).SetupWithManager(mgr); err != nil {
		fmt.Println("controller:", err)
		os.Exit(2)
	}
	cctx, stop := context.WithCancel(ctx)
	go func() { _ = mgr.Start(cctx) }()
	c, _ = client.New(cfg, client.Options{Scheme: scheme})
	cached = mgr.GetClient()
	cachedOff, _ = client.New(cfg, client.Options{Scheme: scheme, Cache: &client.CacheOptions{
		Reader: mgr.GetCache(), EnableReadYourWritesConsistency: ptr.To(false)}})
	code := m.Run()
	stop()
	_ = env.Stop()
	os.Exit(code)
}

func ns(t *testing.T) string {
	t.Helper()
	n := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{GenerateName: "t-"}}
	if err := c.Create(ctx, n); err != nil {
		t.Fatal(err)
	}
	return n.Name
}

const testISBN = "9780000000002"

// secret makes a Secret that has opted in to being read by the controller.
func secret(t *testing.T, ns, name string) {
	t.Helper()
	secretWith(t, ns, name, map[string]string{InputLabel: "true"})
}

func secretWith(t *testing.T, ns, name string, labels map[string]string) {
	t.Helper()
	s := &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name, Labels: labels}, StringData: map[string]string{"isbn": testISBN}}
	if err := c.Create(ctx, s); err != nil {
		t.Fatal(err)
	}
}

// foreignConfigMap makes a ConfigMap that no Shelf controls, as another team
// or tool would.
func foreignConfigMap(t *testing.T, ns, name string) *corev1.ConfigMap {
	t.Helper()
	cm := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}, Data: map[string]string{"owner": "another team"}}
	if err := c.Create(ctx, cm); err != nil {
		t.Fatal(err)
	}
	return cm
}

// untouched fails the test unless the ConfigMap is exactly as it was made:
// same resourceVersion, same data, and no owner reference.
func untouched(t *testing.T, before *corev1.ConfigMap) {
	t.Helper()
	var now corev1.ConfigMap
	if err := c.Get(ctx, client.ObjectKeyFromObject(before), &now); err != nil {
		t.Fatalf("the foreign ConfigMap %s is gone: %v", before.Name, err)
	}
	if now.ResourceVersion != before.ResourceVersion || len(now.OwnerReferences) != 0 || now.Data["owner"] != "another team" {
		t.Fatalf("the foreign ConfigMap %s was written: %+v", before.Name, now)
	}
}

func reason(s *Shelf) string { return meta.FindStatusCondition(s.Status.Conditions, "Ready").Reason }

// gone waits until the Shelf no longer exists, so its finalizer has run.
func gone(t *testing.T, key client.ObjectKey) {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		if apierrors.IsNotFound(c.Get(ctx, key, &Shelf{})) {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("Shelf %s was not deleted: its finalizer never cleared", key)
}

// receipts lists the receipts written for one Shelf UID.
func receipts(t *testing.T, ns string, uid types.UID) []corev1.ConfigMap {
	t.Helper()
	var l corev1.ConfigMapList
	if err := c.List(ctx, &l, client.InNamespace(ns), client.MatchingLabels{receiptLabel: string(uid)}); err != nil {
		t.Fatal(err)
	}
	return l.Items
}

func shelf(t *testing.T, ns, name string) *Shelf {
	t.Helper()
	s := &Shelf{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}, Spec: ShelfSpec{Title: "Dune", IsbnSecret: "isbn"}}
	if err := c.Create(ctx, s); err != nil {
		t.Fatal(err)
	}
	return s
}

// ready waits until the Shelf says Ready=want for its current generation.
func ready(t *testing.T, key client.ObjectKey, want metav1.ConditionStatus, wait time.Duration) *Shelf {
	t.Helper()
	var s Shelf
	deadline := time.Now().Add(wait)
	for time.Now().Before(deadline) {
		if c.Get(ctx, key, &s) == nil {
			cond := meta.FindStatusCondition(s.Status.Conditions, "Ready")
			if cond != nil && cond.Status == want && s.Status.ObservedGeneration == s.Generation {
				return &s
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("Shelf %s is not Ready=%s after %s: %+v", key, want, wait, s.Status)
	return nil
}

func TestReconcileOwnsAConfigMap(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	s := shelf(t, n, "dune")
	got := ready(t, client.ObjectKeyFromObject(s), metav1.ConditionTrue, 20*time.Second)
	var cm corev1.ConfigMap
	if err := c.Get(ctx, client.ObjectKey{Namespace: n, Name: "dune-shelf"}, &cm); err != nil {
		t.Fatal(err)
	}
	owner := metav1.GetControllerOf(&cm)
	if owner == nil || owner.UID != got.UID {
		t.Fatalf("ConfigMap has no controller owner reference to the Shelf: %+v", cm.OwnerReferences)
	}
	t.Logf("ConfigMap data %v, owner %s/%s, observedGeneration %d == generation %d",
		cm.Data, owner.Kind, owner.Name, got.Status.ObservedGeneration, got.Generation)
	if cm.Data["isbn"] != testISBN {
		t.Fatalf("data %v", cm.Data)
	}
}

// The planted bug lives here: with `-tags bug` the Secret that arrives later is
// never noticed, and this test fails.
func TestSecretArrivesLater(t *testing.T) {
	n := ns(t)
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	got := ready(t, key, metav1.ConditionFalse, 20*time.Second)
	t.Logf("before the Secret: Ready=%s reason=%s", meta.FindStatusCondition(got.Status.Conditions, "Ready").Status,
		meta.FindStatusCondition(got.Status.Conditions, "Ready").Reason)
	secret(t, n, "isbn")
	ready(t, key, metav1.ConditionTrue, 20*time.Second)
	t.Log("after the Secret: Ready=True")
}

func TestLevelTriggeredAndIdempotent(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	ready(t, key, metav1.ConditionTrue, 20*time.Second)
	// Someone edits the owned ConfigMap by hand. The controller is level
	// triggered, so it sets the data back from the Shelf.
	cmKey := client.ObjectKey{Namespace: n, Name: "dune-shelf"}
	var cm corev1.ConfigMap
	_ = c.Get(ctx, cmKey, &cm)
	cm.Data["title"] = "vandalised"
	if err := c.Update(ctx, &cm); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		_ = c.Get(ctx, cmKey, &cm)
		if cm.Data["title"] == "Dune" {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if cm.Data["title"] != "Dune" {
		t.Fatalf("drift was not repaired: %v", cm.Data)
	}
	// Idempotent: with nothing left to change, nothing is written.
	time.Sleep(2 * time.Second)
	var cm2 corev1.ConfigMap
	var s1, s2 Shelf
	_ = c.Get(ctx, key, &s1)
	time.Sleep(2 * time.Second)
	_ = c.Get(ctx, cmKey, &cm2)
	_ = c.Get(ctx, key, &s2)
	t.Logf("drift repaired; ConfigMap resourceVersion %s -> %s, Shelf %s -> %s over 2s",
		cm.ResourceVersion, cm2.ResourceVersion, s1.ResourceVersion, s2.ResourceVersion)
	if s1.ResourceVersion != s2.ResourceVersion {
		t.Fatalf("the Shelf is still being written to: a hot loop")
	}
	if cm.ResourceVersion != cm2.ResourceVersion {
		t.Fatalf("the ConfigMap is still being written to: a hot loop")
	}
}

func TestFinalizerRunsBeforeDelete(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	got := ready(t, key, metav1.ConditionTrue, 20*time.Second)
	t.Logf("finalizers while alive: %v", got.Finalizers)
	if err := c.Delete(ctx, got); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		if apierrors.IsNotFound(c.Get(ctx, key, &Shelf{})) {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	rs := receipts(t, n, got.UID)
	if len(rs) != 1 {
		t.Fatalf("the finalizer did not run: %d receipts for the Shelf", len(rs))
	}
	t.Logf("Shelf is gone and the receipt %s says %v", rs[0].Name, rs[0].Data)
}

// The Secret is chosen by whoever writes the Shelf, so the controller reads
// only a Secret that opted in. A Secret without the label is refused, and none
// of its data reaches a ConfigMap.
func TestUnlabelledSecretIsRefused(t *testing.T) {
	n := ns(t)
	secretWith(t, n, "isbn", nil)
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	got := ready(t, key, metav1.ConditionFalse, 20*time.Second)
	cond := meta.FindStatusCondition(got.Status.Conditions, "Ready")
	t.Logf("Ready=%s reason=%s: %s", cond.Status, cond.Reason, cond.Message)
	if cond.Reason != "SecretNotAllowed" || strings.Contains(cond.Message, testISBN) {
		t.Fatalf("unexpected condition: %+v", cond)
	}
	time.Sleep(2 * time.Second) // time for a wrong write to happen
	var cms corev1.ConfigMapList
	if err := c.List(ctx, &cms, client.InNamespace(n)); err != nil {
		t.Fatal(err)
	}
	for _, cm := range cms.Items {
		for k, v := range cm.Data {
			if strings.Contains(v, testISBN) {
				t.Fatalf("ConfigMap %s holds the Secret's data under %q", cm.Name, k)
			}
		}
	}
	if !apierrors.IsNotFound(c.Get(ctx, client.ObjectKey{Namespace: n, Name: "dune-shelf"}, &corev1.ConfigMap{})) {
		t.Fatal("a ConfigMap was made from a Secret that did not opt in")
	}
	t.Logf("%d ConfigMaps in the namespace, none with the ISBN", len(cms.Items))

	// The owner of the Secret opts it in, and the Shelf recovers on its own.
	var sec corev1.Secret
	_ = c.Get(ctx, client.ObjectKey{Namespace: n, Name: "isbn"}, &sec)
	sec.Labels = map[string]string{InputLabel: "true"}
	if err := c.Update(ctx, &sec); err != nil {
		t.Fatal(err)
	}
	ready(t, key, metav1.ConditionTrue, 20*time.Second)
	t.Log("after the label: Ready=True")
}

// A Shelf named after a ConfigMap that already exists must not take it over.
func TestForeignConfigMapIsNotTakenOver(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	foreign := foreignConfigMap(t, n, "dune-shelf")
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	got := ready(t, key, metav1.ConditionFalse, 20*time.Second)
	cond := meta.FindStatusCondition(got.Status.Conditions, "Ready")
	t.Logf("Ready=%s reason=%s: %s", cond.Status, cond.Reason, cond.Message)
	if cond.Reason != "ConfigMapConflict" || !strings.Contains(cond.Message, "dune-shelf") {
		t.Fatalf("unexpected condition: %+v", cond)
	}
	time.Sleep(2 * time.Second) // a wrong write would show by now
	untouched(t, foreign)
	// Deleting the Shelf completes, and the foreign ConfigMap stays. (envtest
	// has no garbage collector; the lab shows the same on a real cluster.)
	if err := c.Delete(ctx, got); err != nil {
		t.Fatal(err)
	}
	gone(t, key)
	untouched(t, foreign)
	t.Log("the Shelf is gone and the foreign ConfigMap is as it was made")
}

// The conflict clears when the other ConfigMap goes away.
func TestConflictClearsWhenTheOtherConfigMapGoes(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	foreign := foreignConfigMap(t, n, "dune-shelf")
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	ready(t, key, metav1.ConditionFalse, 20*time.Second)
	if err := c.Delete(ctx, foreign); err != nil {
		t.Fatal(err)
	}
	got := ready(t, key, metav1.ConditionTrue, 20*time.Second)
	var cm corev1.ConfigMap
	if err := c.Get(ctx, client.ObjectKeyFromObject(foreign), &cm); err != nil {
		t.Fatal(err)
	}
	if owner := metav1.GetControllerOf(&cm); owner == nil || owner.UID != got.UID {
		t.Fatalf("the new ConfigMap is not controlled by the Shelf: %+v", cm.OwnerReferences)
	}
}

// The receipt used to have the fixed name <shelf>-receipt, written with
// ForceOwnership. A ConfigMap with that name must not be touched, and it must
// not stop the Shelf from being deleted.
func TestReceiptNameCollisionDoesNotBlockDeletion(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	foreign := immutableConfigMap(t, n, "dune-receipt")
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	got := ready(t, key, metav1.ConditionTrue, 20*time.Second)
	if err := c.Delete(ctx, got); err != nil {
		t.Fatal(err)
	}
	gone(t, key)
	untouched(t, foreign)
	rs := receipts(t, n, got.UID)
	if len(rs) != 1 || !strings.HasPrefix(rs[0].Name, "dune-receipt-") || rs[0].Data["uid"] != string(got.UID) {
		t.Fatalf("expected one generated receipt for the Shelf, got %+v", rs)
	}
	t.Logf("the Shelf is gone; receipt %s written; ConfigMap dune-receipt untouched", rs[0].Name)
}

// A pass that wrote the receipt and then failed before it removed the
// finalizer runs again. It finds the receipt by its label and writes no second.
func TestFinalizeIsIdempotent(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	got := ready(t, key, metav1.ConditionTrue, 20*time.Second)
	earlier := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Namespace: n, GenerateName: "dune-receipt-",
		Labels: map[string]string{receiptLabel: string(got.UID)}}, Data: map[string]string{"uid": string(got.UID)}}
	if err := c.Create(ctx, earlier); err != nil {
		t.Fatal(err)
	}
	if err := c.Delete(ctx, got); err != nil {
		t.Fatal(err)
	}
	gone(t, key)
	if rs := receipts(t, n, got.UID); len(rs) != 1 {
		t.Fatalf("expected the one earlier receipt, got %d", len(rs))
	}
}

// When the Shelf's namespace is terminating, the API server refuses to create
// the receipt. The finalizer must clear anyway. envtest has no namespace
// controller, so the namespace stays Terminating once it is deleted.
func TestFinalizerClearsInATerminatingNamespace(t *testing.T) {
	n := ns(t)
	secret(t, n, "isbn")
	s := shelf(t, n, "dune")
	key := client.ObjectKeyFromObject(s)
	got := ready(t, key, metav1.ConditionTrue, 20*time.Second)
	if err := c.Delete(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: n}}); err != nil {
		t.Fatal(err)
	}
	if err := c.Delete(ctx, got); err != nil {
		t.Fatal(err)
	}
	gone(t, key)
	if rs := receipts(t, n, got.UID); len(rs) != 0 {
		t.Fatalf("expected no receipt in a terminating namespace, got %d", len(rs))
	}
	t.Logf("the namespace was terminating: the Shelf is gone and no receipt was written")
}

// afterGet runs hook once, right after the first Get, whatever it returned.
type afterGet struct {
	client.Reader
	hook func()
}

func (a *afterGet) Get(ctx context.Context, key client.ObjectKey, obj client.Object, opts ...client.GetOption) error {
	err := a.Reader.Get(ctx, key, obj, opts...)
	if h := a.hook; h != nil {
		a.hook = nil
		h()
	}
	return err
}

// writeConfigMap itself must close the window between its read and its write.
// In each case someone else takes the name just after the read. If the Shelf's
// ConfigMap was read, it is deleted and replaced, and the apply must be
// refused with 409. If nothing was read, the create must be refused with
// AlreadyExists. Either way the new ConfigMap is left as it was made.
func TestWriteConfigMapRefusesAConfigMapReplacedAfterTheRead(t *testing.T) {
	n := ns(t)
	owner := &Shelf{ObjectMeta: metav1.ObjectMeta{Namespace: n, Name: "dune", UID: "11111111-2222-3333-4444-555555555555"}}
	data := map[string]string{"title": "Dune"}
	mine := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Namespace: n, Name: "dune-shelf",
		OwnerReferences: []metav1.OwnerReference{*metav1.NewControllerRef(owner, GroupVersion.WithKind("Shelf"))}}, Data: data}
	if err := c.Create(ctx, mine); err != nil {
		t.Fatal(err)
	}
	var replacement *corev1.ConfigMap
	r := &Reconciler{Client: c, APIReader: &afterGet{Reader: c, hook: func() {
		if err := c.Delete(ctx, mine); err != nil {
			t.Fatal(err)
		}
		replacement = foreignConfigMap(t, n, "dune-shelf")
	}}}
	conflict, err := r.writeConfigMap(ctx, owner, "dune-shelf", data)
	if !apierrors.IsConflict(err) {
		t.Fatalf("applied over a replaced ConfigMap: conflict=%v, expected 409, got %v", conflict, err)
	}
	untouched(t, replacement)
	t.Logf("the ConfigMap was replaced after the read: %v", err)

	r = &Reconciler{Client: c, APIReader: &afterGet{Reader: c, hook: func() {
		replacement = foreignConfigMap(t, n, "dune-new-shelf")
	}}}
	_, err = r.writeConfigMap(ctx, owner, "dune-new-shelf", data)
	if !apierrors.IsAlreadyExists(err) {
		t.Fatalf("created over a ConfigMap made after the read: expected AlreadyExists, got %v", err)
	}
	untouched(t, replacement)
	t.Logf("the name was taken after the read: %v", err)
}

// This shows the API server's side of it, with no controller code: an apply
// that carries the resourceVersion that was read. If the ConfigMap is deleted
// and someone else makes one with the same name in between, the apply is
// refused with 409 and the new ConfigMap is not written. The test above
// checks that writeConfigMap sends that resourceVersion.
func TestApplyWithAStaleResourceVersionIsRefused(t *testing.T) {
	n := ns(t)
	mine := foreignConfigMap(t, n, "dune-shelf") // stands for the controller's own, as read
	if err := c.Delete(ctx, mine); err != nil {
		t.Fatal(err)
	}
	replacement := foreignConfigMap(t, n, "dune-shelf") // someone else's, same name
	apply := corev1ac.ConfigMap("dune-shelf", n).WithResourceVersion(mine.ResourceVersion).
		WithData(map[string]string{"title": "Dune"})
	err := c.Apply(ctx, apply, client.FieldOwner(fieldOwner), client.ForceOwnership)
	if !apierrors.IsConflict(err) {
		t.Fatalf("expected 409 Conflict, got %v", err)
	}
	untouched(t, replacement)
	t.Logf("apply with the old resourceVersion: %v", err)
}

// A controller that creates an object and reads it straight back through a
// cache can see "not found". This counts how often, with and without the
// read-your-writes option, against an uncached read as the control. Each
// client reads back what it wrote itself, which is what the option covers.
func TestStaleReadAfterWrite(t *testing.T) {
	n := ns(t)
	const rounds = 300
	miss := map[string]int{}
	for _, tc := range []struct {
		name string
		cl   client.Client
	}{{"cache, read-your-writes off", cachedOff}, {"cache, read-your-writes on", cached}, {"direct read", c}} {
		for i := 0; i < rounds; i++ {
			cm := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Namespace: n, Name: fmt.Sprintf("%d-%d", len(tc.name), i)}}
			if err := tc.cl.Create(ctx, cm); err != nil { // the same client writes, then reads
				t.Fatal(err)
			}
			if apierrors.IsNotFound(tc.cl.Get(ctx, client.ObjectKeyFromObject(cm), &corev1.ConfigMap{})) {
				miss[tc.name]++
			}
		}
		t.Logf("%-28s: %d of %d reads right after a write saw NotFound", tc.name, miss[tc.name], rounds)
	}
	if miss["cache, read-your-writes on"] != 0 || miss["direct read"] != 0 {
		t.Fatalf("read-your-writes or the direct read missed a write: %v", miss)
	}
}

// immutableConfigMap is a foreign ConfigMap that the API server will not let
// anyone write to. A finalizer that needed to write it would never clear.
func immutableConfigMap(t *testing.T, ns, name string) *corev1.ConfigMap {
	t.Helper()
	cm := foreignConfigMap(t, ns, name)
	cm.Immutable = ptr.To(true)
	if err := c.Update(ctx, cm); err != nil {
		t.Fatal(err)
	}
	return cm
}
