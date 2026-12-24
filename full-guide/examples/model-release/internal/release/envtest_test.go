package release

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

// TestAgainstAnAPIServer checks what a fake cannot: the CRD's rules, server-side
// apply's conflict with a person, and that the Jobs are accepted.
func TestAgainstAnAPIServer(t *testing.T) {
	crds := os.Getenv("GATEWAY_CRDS")
	if os.Getenv("KUBEBUILDER_ASSETS") == "" || crds == "" {
		t.Skip("set KUBEBUILDER_ASSETS (setup-envtest) and GATEWAY_CRDS to run this")
	}
	env := &envtest.Environment{CRDDirectoryPaths: []string{"../../deploy/crd.yaml", crds}, ErrorIfCRDPathMissing: true}
	cfg, err := env.Start()
	must(t, err)
	defer func() { _ = env.Stop() }()
	s := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(s)
	_ = v1.AddToScheme(s)
	c, err := client.New(cfg, client.Options{Scheme: s})
	must(t, err)
	ctx := context.Background()
	must(t, c.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "serve"}}))
	k := &Kube{Client: c, Namespace: "serve", EvalNS: "default", Gateway: "llm", Scorer: "scorer:v1"}

	w := newWorld(t)
	w.add("v1", "a", 60)
	r := w.releases[0].DeepCopy()
	r.Namespace, r.CreationTimestamp = "serve", metav1.Time{}
	r.Spec.Image = "engine@sha256:" + digest("e")
	bad := r.DeepCopy()
	bad.Name, bad.Spec.Image = "tagged", "engine:latest"
	if err := c.Create(ctx, bad); err == nil {
		t.Fatal("an image without a digest was accepted")
	}
	wide := r.DeepCopy()
	wide.Name, wide.Spec.Margins.Accuracy = "wide", 1000
	if err := c.Create(ctx, wide); err == nil {
		t.Fatal("margins that switch the gate off were accepted")
	}
	t.Log("a margin of 1000 is refused")
	must(t, c.Create(ctx, r))
	changed := r.DeepCopy()
	changed.Spec.Model = digest("b")
	err = c.Update(ctx, changed)
	if err == nil || !strings.Contains(err.Error(), "immutable") {
		t.Fatalf("the model was changed: %v", err)
	}
	t.Log("changing the model is refused")
	r.Spec.Paused = true
	must(t, c.Update(ctx, r))

	for _, kind := range []string{"verify", "evaluate"} {
		name, state, _, err := k.Job(ctx, r, kind, "v1-"+kind)
		must(t, err)
		if _, _, _, err := k.Job(ctx, r, kind, name); err != nil || state != JobRunning {
			t.Fatal(state, err)
		}
	}
	var jobs batchv1.JobList
	must(t, c.List(ctx, &jobs))
	if len(jobs.Items) != 2 {
		t.Fatalf("%d Jobs", len(jobs.Items))
	}

	route := k.route("llm", Blue, 100)
	must(t, c.Apply(ctx, client.ApplyConfigurationFromUnstructured(route), client.FieldOwner(Manager)))
	must(t, k.Weights(ctx, "llm", Green, 10))
	must(t, k.Weights(ctx, "llm", Green, 50))
	t.Log("the controller changed its own weights twice")
	// What kubectl patch does: a person writes the weights.
	person := k.route("llm", Green, 25)
	patch, err := person.MarshalJSON()
	must(t, err)
	must(t, c.Patch(ctx, person, client.RawPatch(types.MergePatchType, patch), client.FieldOwner("kubectl-patch")))
	err = k.Weights(ctx, "llm", Green, 100)
	if !errors.Is(err, ErrTaken) || !strings.Contains(err.Error(), "kubectl-patch") {
		t.Fatalf("want a conflict that names the person, got %v", err)
	}
	t.Log("after a person's patch:", err)
	live := &unstructured.Unstructured{Object: map[string]any{"apiVersion": "gateway.networking.k8s.io/v1", "kind": "HTTPRoute"}}
	must(t, c.Get(ctx, client.ObjectKey{Namespace: "serve", Name: "llm"}, live))
	for _, m := range live.GetManagedFields() {
		t.Logf("managedFields: %s by %s", m.Manager, m.Operation)
	}
	// Handing the route back. Applying the values it already has, even with
	// force, only makes the two managers share them.
	same := k.route("llm", Green, 25)
	must(t, c.Apply(ctx, client.ApplyConfigurationFromUnstructured(same), client.FieldOwner(Manager), client.ForceOwnership))
	if err := k.Weights(ctx, "llm", Green, 100); !errors.Is(err, ErrTaken) {
		t.Fatalf("applying the same values took the route back: %v", err)
	}
	t.Log("after a forced apply of the same values: still a conflict")
	// A different value, forced, moves the ownership.
	different := k.route("llm", Green, 26)
	must(t, c.Apply(ctx, client.ApplyConfigurationFromUnstructured(different), client.FieldOwner(Manager), client.ForceOwnership))
	must(t, k.Weights(ctx, "llm", Green, 100))
	t.Log("after a forced apply of a different value: the controller writes again")

	one := int32(0)
	d := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "llm-blue", Namespace: "serve"}, Spec: appsv1.DeploymentSpec{
		Replicas: &one, Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "x"}},
		Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"app": "x"}}, Spec: corev1.PodSpec{
			InitContainers: []corev1.Container{{Name: "verify", Image: "scorer:v1"}},
			Containers:     []corev1.Container{{Name: "llama", Image: "old"}}}}}}
	must(t, c.Create(ctx, d, client.FieldOwner("lab")))
	must(t, k.Deploy(ctx, Blue, r))
	must(t, k.Stop(ctx, Blue))
	must(t, k.Deploy(ctx, Blue, r))
	got, err := k.slot(ctx, Blue)
	must(t, err)
	if *got.Spec.Replicas != 1 || got.Spec.Template.Spec.Containers[0].Image != r.Spec.Image {
		t.Fatal("the slot was not pointed at the release")
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
