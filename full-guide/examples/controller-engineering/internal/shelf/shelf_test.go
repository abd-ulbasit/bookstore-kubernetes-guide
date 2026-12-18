package shelf

import (
	"context"
	"fmt"
	"os"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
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
	if err := (&Reconciler{Client: mgr.GetClient(), APIReader: mgr.GetAPIReader()}).SetupWithManager(mgr); err != nil {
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

func secret(t *testing.T, ns, name string) {
	t.Helper()
	s := &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name}, StringData: map[string]string{"isbn": "9780000000002"}}
	if err := c.Create(ctx, s); err != nil {
		t.Fatal(err)
	}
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
	if cm.Data["isbn"] != "9780000000002" {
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
	var receipt corev1.ConfigMap
	if err := c.Get(ctx, client.ObjectKey{Namespace: n, Name: "dune-receipt"}, &receipt); err != nil {
		t.Fatalf("the finalizer did not run: %v", err)
	}
	t.Logf("Shelf is gone and the receipt says %v", receipt.Data)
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
