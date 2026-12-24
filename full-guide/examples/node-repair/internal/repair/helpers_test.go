package repair

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/intstr"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

const bad = corev1.NodeConditionType("GPUFatalXid")

// world is a cluster and a repair service that outlive any one controller.
type world struct {
	t       *testing.T
	base    client.WithWatch
	now     time.Time
	started map[string]string // repair key -> node: repairs the service began
	passed  map[string]bool   // node -> an acceptance Job passed since the taint went on
	held    map[string]bool   // node -> our taint was on it at the last check
	deleted map[string]int    // node -> repairs a person deleted
	uids    int
	writes  int
	dieAt   int // the controller dies right after this write; 0 is never
	dead    bool
	broken  []string
	cfg     Config
	ctl     *Reconciler
}

var errDead = errors.New("the controller was killed")

func newWorld(t *testing.T, nodes int, objs ...client.Object) *world {
	s := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(s)
	_ = v1.AddToScheme(s)
	w := &world{t: t, now: time.Unix(1_800_000_000, 0), started: map[string]string{}, passed: map[string]bool{},
		held: map[string]bool{}, deleted: map[string]int{}}
	for i := range nodes {
		name := fmt.Sprintf("n%d", i)
		objs = append(objs, &corev1.Node{
			ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{PoolLabel: "gpu", corev1.LabelHostname: name}},
			Status:     corev1.NodeStatus{Conditions: []corev1.NodeCondition{{Type: corev1.NodeReady, Status: corev1.ConditionTrue}}},
		})
	}
	objs = append(objs, &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: TemplateName, Namespace: "sys"},
		Data:       map[string]string{"job.yaml": "apiVersion: batch/v1\nkind: Job\nspec:\n  template:\n    spec:\n      containers: [{name: t, image: x}]\n"},
	})
	w.base = fake.NewClientBuilder().WithScheme(s).WithObjects(objs...).
		WithStatusSubresource(&v1.NodeRepair{}, &batchv1.Job{}, &corev1.Node{}).
		WithIndex(&corev1.Pod{}, "spec.nodeName", func(o client.Object) []string { return []string{o.(*corev1.Pod).Spec.NodeName} }).
		Build()
	w.cfg = Config{Condition: bad, Hold: 30 * time.Second, MaxOut: intstr.FromInt32(1), BreakerPercent: 50,
		Window: 10 * time.Minute, DrainTimeout: time.Minute, RepairTimeout: time.Hour, TestTimeout: time.Hour,
		Poll: time.Second, Namespace: "sys"}
	w.start()
	return w
}

// after is called once a write has landed: it checks the invariants, then
// perhaps kills the controller, which never learns that the write succeeded.
func (w *world) after() error {
	w.writes++
	w.check()
	if w.writes == w.dieAt {
		w.dead = true
		return errDead
	}
	return nil
}

func (w *world) write(do func() error) error {
	if w.dead {
		return errDead
	}
	if err := do(); err != nil {
		return err
	}
	return w.after()
}

func (w *world) alive() error {
	if w.dead {
		return errDead
	}
	return nil
}

// start makes a new controller with nothing in memory.
func (w *world) start() {
	w.dead = false
	c := interceptor.NewClient(w.base, interceptor.Funcs{
		Get: func(ctx context.Context, c client.WithWatch, k client.ObjectKey, o client.Object, opts ...client.GetOption) error {
			if err := w.alive(); err != nil {
				return err
			}
			return c.Get(ctx, k, o, opts...)
		},
		List: func(ctx context.Context, c client.WithWatch, l client.ObjectList, opts ...client.ListOption) error {
			if err := w.alive(); err != nil {
				return err
			}
			return c.List(ctx, l, opts...)
		},
		Create: func(ctx context.Context, c client.WithWatch, o client.Object, opts ...client.CreateOption) error {
			return w.write(func() error {
				w.uids++ // the API server gives each object a new UID
				o.SetUID(types.UID(fmt.Sprintf("%08d-uid", w.uids)))
				return c.Create(ctx, o, opts...)
			})
		},
		Patch: func(ctx context.Context, c client.WithWatch, o client.Object, p client.Patch, opts ...client.PatchOption) error {
			return w.write(func() error { return c.Patch(ctx, o, p, opts...) })
		},
		SubResourceUpdate: func(ctx context.Context, c client.Client, sub string, o client.Object, opts ...client.SubResourceUpdateOption) error {
			return w.write(func() error { return c.SubResource(sub).Update(ctx, o, opts...) })
		},
		SubResourceCreate: func(ctx context.Context, c client.Client, sub string, o, s client.Object, opts ...client.SubResourceCreateOption) error {
			return w.write(func() error { return c.SubResource(sub).Create(ctx, o, s, opts...) })
		},
	})
	w.ctl = &Reconciler{Client: c, Live: c, Service: w, Cfg: w.cfg, Now: func() time.Time { return w.now }}
}

// Repair is the fake service: idempotent in key, and done at once.
func (w *world) Repair(_ context.Context, key, node string) (State, error) {
	if w.dead {
		return "", errDead
	}
	if _, ok := w.started[key]; !ok {
		w.started[key] = node
		if err := w.after(); err != nil {
			return "", err
		}
	}
	return Done, nil
}

func (w *world) nodes() []corev1.Node {
	var l corev1.NodeList
	must(w.t, w.base.List(context.Background(), &l))
	return l.Items
}

func (w *world) node(name string) *corev1.Node {
	var n corev1.Node
	must(w.t, w.base.Get(context.Background(), client.ObjectKey{Name: name}, &n))
	return &n
}

func (w *world) repairs() []v1.NodeRepair {
	var l v1.NodeRepairList
	must(w.t, w.base.List(context.Background(), &l))
	return l.Items
}

// signal writes the node condition, as a detector would.
func (w *world) signal(name string, on bool) {
	n := w.node(name)
	s := corev1.ConditionFalse
	if on {
		s = corev1.ConditionTrue
	}
	if c := condition(n, bad); c != nil {
		if c.Status == s {
			return
		}
		c.Status, c.LastTransitionTime = s, metav1.NewTime(w.now)
	} else {
		n.Status.Conditions = append(n.Status.Conditions,
			corev1.NodeCondition{Type: bad, Status: s, LastTransitionTime: metav1.NewTime(w.now)})
	}
	must(w.t, w.base.Status().Update(context.Background(), n))
}

func (w *world) cordon(name string, on bool) {
	n := w.node(name)
	n.Spec.Unschedulable = on
	must(w.t, w.base.Update(context.Background(), n))
}

// finishJobs ends every unfinished acceptance Job.
func (w *world) finishJobs(pass bool) {
	var l batchv1.JobList
	must(w.t, w.base.List(context.Background(), &l))
	for i := range l.Items {
		j := &l.Items[i]
		if len(j.Status.Conditions) > 0 {
			continue
		}
		t := batchv1.JobFailed
		if pass {
			t = batchv1.JobComplete
			w.passed[j.Spec.Template.Spec.NodeSelector[corev1.LabelHostname]] = true
		}
		j.Status.Conditions = []batchv1.JobCondition{{Type: t, Status: corev1.ConditionTrue}}
		must(w.t, w.base.Status().Update(context.Background(), j))
	}
}

// pass reconciles one node once.
func (w *world) pass(name string) {
	_, err := w.ctl.Reconcile(context.Background(), ctrl.Request{NamespacedName: types.NamespacedName{Name: name}})
	if w.dead {
		w.start()
		return
	}
	must(w.t, err)
}

// run reconciles every node n times, a second apart.
func (w *world) run(n int) {
	for range n {
		for _, node := range w.nodes() {
			w.pass(node.Name)
		}
		w.now = w.now.Add(time.Second)
	}
}

func (w *world) phase(node string) (v1.Phase, string) {
	for _, r := range w.repairs() {
		if r.Spec.NodeName == node && r.Status.Phase != v1.Returned {
			return r.Status.Phase, r.Status.Reason
		}
	}
	return "", ""
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// pod is a Pod that a ReplicaSet owns, bound to a node.
func pod(name, node string) *corev1.Pod {
	yes := true
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "apps", OwnerReferences: []metav1.OwnerReference{
			{APIVersion: "apps/v1", Kind: "ReplicaSet", Name: "rs", UID: "u", Controller: &yes}}},
		Spec: corev1.PodSpec{NodeName: node},
	}
}
