package repair

import (
	"context"
	"os"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/intstr"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

// TestAgainstAnAPIServer runs the incident as far as it can without a kubelet,
// against a real kube-apiserver: the CRD's schema, the status subresource, the
// Pod field selector and the Job are the real ones. The nodes hold no Pods.
func TestAgainstAnAPIServer(t *testing.T) {
	if os.Getenv("KUBEBUILDER_ASSETS") == "" {
		t.Skip("set KUBEBUILDER_ASSETS (setup-envtest) to run this")
	}
	env := &envtest.Environment{CRDDirectoryPaths: []string{"../../deploy/crd.yaml"}, ErrorIfCRDPathMissing: true}
	cfg, err := env.Start()
	must(t, err)
	defer func() { _ = env.Stop() }()
	s := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(s)
	_ = v1.AddToScheme(s)
	c, err := client.New(cfg, client.Options{Scheme: s})
	must(t, err)
	ctx := context.Background()

	must(t, c.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "sys"}}))
	must(t, c.Create(ctx, &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: TemplateName, Namespace: "sys"},
		Data: map[string]string{"job.yaml": "apiVersion: batch/v1\nkind: Job\nspec:\n  template:\n    spec:\n      restartPolicy: Never\n      containers: [{name: t, image: x}]\n"}}))
	now := time.Now()
	for _, name := range []string{"n0", "n1"} {
		n := &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{PoolLabel: "gpu", corev1.LabelHostname: name}}}
		must(t, c.Create(ctx, n))
		n.Status.Conditions = []corev1.NodeCondition{
			{Type: corev1.NodeReady, Status: corev1.ConditionTrue},
			{Type: bad, Status: corev1.ConditionTrue, LastTransitionTime: metav1.NewTime(now.Add(-time.Minute))}}
		must(t, c.Status().Update(ctx, n))
	}
	w := &world{t: t, started: map[string]string{}}
	w.ctl = &Reconciler{Client: c, Live: c, Service: serviceFunc(w.started), Now: time.Now, Cfg: Config{
		Condition: bad, Hold: time.Second, MaxOut: intstr.FromInt32(1), Window: time.Hour, DrainTimeout: time.Minute,
		RepairTimeout: time.Minute, TestTimeout: time.Minute, Poll: time.Second, Namespace: "sys"}}
	for range 12 {
		for _, name := range []string{"n0", "n1"} {
			_, err := w.ctl.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: name}})
			must(t, err)
		}
	}
	phases := map[string]v1.Phase{}
	var reps v1.NodeRepairList
	must(t, c.List(ctx, &reps))
	for _, r := range reps.Items {
		phases[r.Spec.NodeName] = r.Status.Phase
	}
	// Repaired: the Job exists and nothing here will run it. n1 waits for the limit.
	if phases["n0"] != v1.Repaired || phases["n1"] != v1.Suspected || len(w.started) != 1 {
		t.Fatalf("phases %v, repairs %d", phases, len(w.started))
	}
	reps.Items[0].Spec.NodeName = "other"
	if err := c.Update(ctx, &reps.Items[0]); err == nil {
		t.Fatal("the CRD let spec be changed")
	}
}

type serviceFunc map[string]string

func (s serviceFunc) Repair(_ context.Context, key, node string) (State, error) {
	s[key] = node
	return Done, nil
}
