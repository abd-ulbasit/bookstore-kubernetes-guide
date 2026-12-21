package etcdop

import (
	"context"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
)

// ---- the pure planner: no API server, no etcd ------------------------------

func healthyAll(ms ...Member) map[uint64]Health {
	h := map[uint64]Health{}
	for _, m := range ms {
		h[m.ID] = Health{Version: "3.6.18", Leader: 1}
	}
	return h
}

func fiveMembers() []Member {
	var ms []Member
	for i := range 5 {
		ms = append(ms, Member{ID: uint64(i + 1), Name: fmt.Sprintf("etcd-%d", i)})
	}
	return ms
}

func podsFor(ms []Member, image string) map[string]PodState {
	p := map[string]PodState{}
	for _, m := range ms {
		p[m.Name] = PodState{Image: image}
	}
	return p
}

// Five members, two of them silent, and a request for three: removing a healthy
// member would leave two of four, and quorum for four is three.
func TestPlanScaleDownRefusalWhenQuorumWouldBreak(t *testing.T) {
	ms := fiveMembers()
	o := Observed{Bootstrapped: true, Reachable: true, Members: ms, LeaderID: 1, Settled: true,
		Health: healthyAll(ms[0], ms[3], ms[4]), Pods: podsFor(ms, "img"), PVCs: map[string]bool{}}
	for _, m := range ms {
		o.PVCs[m.Name] = true
	}
	a := Plan(Desired{Replicas: 3, Image: "img", Version: "3.6.18"}, o)
	if a.Kind != Blocked || a.Reason != "ScaleDownUnsafe" {
		t.Fatalf("want a refusal, got %+v", a)
	}
	want := "removing etcd-4 would leave 2 healthy of 4 members; quorum for 4 is 3"
	if a.Message != want {
		t.Fatalf("message %q, want %q", a.Message, want)
	}
}

func TestPlanScaleDownAllowedWhenAllHealthy(t *testing.T) {
	ms := fiveMembers()
	o := Observed{Bootstrapped: true, Reachable: true, Members: ms, LeaderID: 5, Settled: true,
		Health: healthyAll(ms...), Pods: podsFor(ms, "img"), PVCs: map[string]bool{}}
	for _, m := range ms {
		o.PVCs[m.Name] = true
	}
	a := Plan(Desired{Replicas: 3, Image: "img", Version: "3.6.18"}, o)
	// etcd-4 leads here, so the highest member that does not lead goes: etcd-3.
	if a.Kind != RemoveMember || a.Member != "etcd-3" {
		t.Fatalf("got %+v", a)
	}
}

func TestPlanUpgradeStepsOfOneMinor(t *testing.T) {
	for want, blocked := range map[string]bool{"3.6.19": false, "3.7.0": false, "3.8.0": true, "3.5.30": true, "4.0.0": true} {
		ms := fiveMembers()[:3]
		o := Observed{Bootstrapped: true, Reachable: true, Members: ms, LeaderID: 1, Settled: true,
			Health: healthyAll(ms...), Pods: podsFor(ms, "old"), PVCs: map[string]bool{"etcd-0": true, "etcd-1": true, "etcd-2": true}}
		a := Plan(Desired{Replicas: 3, Image: "new", Version: want}, o)
		if (a.Kind == Blocked) != blocked {
			t.Errorf("version %s: blocked=%v, got %+v", want, blocked, a)
		}
	}
}

// ---- the controller against a real API server and an in-memory etcd ---------

var (
	env *envtest.Environment
	k8s client.WithWatch
)

func TestMain(m *testing.M) {
	if os.Getenv("KUBEBUILDER_ASSETS") == "" {
		fmt.Println("KUBEBUILDER_ASSETS is not set: the envtest tests will skip")
		os.Exit(m.Run())
	}
	env = &envtest.Environment{CRDInstallOptions: envtest.CRDInstallOptions{Paths: []string{"../../deploy/crd.yaml"}, ErrorIfPathMissing: true}}
	rc, err := env.Start()
	if err != nil {
		fmt.Println("envtest:", err)
		os.Exit(1)
	}
	s := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(s)
	_ = AddToScheme(s)
	k8s, err = client.NewWithWatch(rc, client.Options{Scheme: s})
	if err != nil {
		fmt.Println("client:", err)
		os.Exit(1)
	}
	code := m.Run()
	_ = env.Stop()
	os.Exit(code)
}

// fakeEtcd is a cluster's membership as etcd would keep it, with a log of the
// calls the operator made.
type fakeEtcd struct {
	mu       sync.Mutex
	members  []*fakeMember
	nextID   uint64
	leader   uint64
	down     map[string]bool // members that do not answer although their Pod exists
	log      []string
	maxLearn int
}

type fakeMember struct {
	id      uint64
	name    string
	learner bool
	up      bool
	version string
}

func (f *fakeEtcd) record(s string) { f.log = append(f.log, s) }

func (f *fakeEtcd) quorumOK() bool {
	voting, up := 0, 0
	for _, m := range f.members {
		if !m.learner {
			voting++
			if m.up {
				up++
			}
		}
	}
	return voting == 0 || up >= Quorum(voting)
}

func (f *fakeEtcd) Members(context.Context) ([]Member, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if !f.quorumOK() {
		return nil, fmt.Errorf("no quorum")
	}
	var out []Member
	for _, m := range f.members {
		out = append(out, Member{ID: m.id, Name: m.name, Learner: m.learner})
	}
	return out, nil
}

func (f *fakeEtcd) Status(_ context.Context, name string) (Health, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, m := range f.members {
		if m.name == name && m.up {
			return Health{Version: m.version, Leader: f.leader}, nil
		}
	}
	return Health{}, fmt.Errorf("%s does not answer", name)
}

func (f *fakeEtcd) AddLearner(_ context.Context, name string) (Member, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.nextID++
	f.members = append(f.members, &fakeMember{id: f.nextID, name: name, learner: true})
	f.record("add-learner " + name)
	n := 0
	for _, m := range f.members {
		if m.learner {
			n++
		}
	}
	f.maxLearn = max(f.maxLearn, n)
	return Member{ID: f.nextID, Name: name, Learner: true}, nil
}

func (f *fakeEtcd) Promote(_ context.Context, id uint64) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, m := range f.members {
		if m.id == id {
			if !m.up {
				return ErrLearnerNotReady
			}
			m.learner = false
			f.record("promote " + m.name)
		}
	}
	return nil
}

func (f *fakeEtcd) Remove(_ context.Context, id uint64) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	for i, m := range f.members {
		if m.id == id {
			f.record("remove " + m.name)
			f.members = slices.Delete(f.members, i, i+1)
			return nil
		}
	}
	return fmt.Errorf("no member %d", id)
}

func (f *fakeEtcd) MoveLeader(_ context.Context, leader string, id uint64) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.leader = id
	f.record("move-leader to " + f.byID(id))
	return nil
}

func (f *fakeEtcd) byID(id uint64) string {
	for _, m := range f.members {
		if m.id == id {
			return m.name
		}
	}
	return "?"
}

func (f *fakeEtcd) Close() {}

func (f *fakeEtcd) logCopy() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.log)
}

var imgRE = regexp.MustCompile(`etcd:([0-9.]+)@`)

type harness struct {
	t     *testing.T
	ns    string
	name  string
	fake  *fakeEtcd
	r     *Reconciler
	clock time.Time
	order *[]string // fake's calls and the Pod deletions and image patches, in order
}

const (
	img36 = "registry.example/etcd:3.6.18@sha256:0000000000000000000000000000000000000000000000000000000000000036"
	img37 = "registry.example/etcd:3.7.0@sha256:0000000000000000000000000000000000000000000000000000000000000037"
)

func newHarness(t *testing.T, replicas int32) *harness {
	t.Helper()
	if k8s == nil {
		t.Skip("KUBEBUILDER_ASSETS is not set")
	}
	ns := "t-" + strings.ToLower(strings.ReplaceAll(t.Name(), "_", "-"))
	if err := k8s.Create(context.Background(), &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}}); err != nil {
		t.Fatal(err)
	}
	h := &harness{t: t, ns: ns, name: "etcd", fake: &fakeEtcd{down: map[string]bool{}, nextID: 100}, clock: time.Unix(1_800_000_000, 0)}
	h.order = &h.fake.log
	h.r = h.newReconciler()
	c := &EtcdCluster{ObjectMeta: metav1.ObjectMeta{Name: h.name, Namespace: ns},
		Spec: EtcdClusterSpec{Replicas: replicas, Image: img36, Version: "3.6.18", StorageSize: "64Mi", TLSSecret: "etcd-tls", Backup: &BackupSpec{Schedule: "*/5 * * * *"}}}
	if err := k8s.Create(context.Background(), c); err != nil {
		t.Fatal(err)
	}
	return h
}

// newReconciler makes a reconciler with no memory of an earlier one: it is
// what a restarted operator is.
func (h *harness) newReconciler() *Reconciler {
	wrapped := interceptor.NewClient(k8s, interceptor.Funcs{
		Delete: func(ctx context.Context, c client.WithWatch, obj client.Object, opts ...client.DeleteOption) error {
			if _, ok := obj.(*corev1.Pod); ok {
				h.fake.mu.Lock()
				h.fake.record("delete-pod " + obj.GetName())
				h.fake.mu.Unlock()
			}
			return c.Delete(ctx, obj, opts...)
		},
		Patch: func(ctx context.Context, c client.WithWatch, obj client.Object, p client.Patch, opts ...client.PatchOption) error {
			if _, ok := obj.(*corev1.Pod); ok {
				h.fake.mu.Lock()
				h.fake.record("update-image " + obj.GetName())
				h.fake.mu.Unlock()
			}
			return c.Patch(ctx, obj, p, opts...)
		},
	})
	return &Reconciler{Client: wrapped, APIReader: k8s, Settle: 10 * time.Second, Now: func() time.Time { return h.clock },
		NewEtcd: func(*EtcdCluster, []string) (Etcd, error) { return h.fake, nil }}
}

// kubelet plays the node and etcd: a member is up while its Pod exists, and
// runs the version of the image the Pod has.
func (h *harness) kubelet() {
	var pods corev1.PodList
	if err := k8s.List(context.Background(), &pods, client.InNamespace(h.ns)); err != nil {
		h.t.Fatal(err)
	}
	// The PVC protection controller is not running here, so a deleted claim would
	// stay Terminating for ever; remove its finalizer, as the controller does once
	// no Pod uses the claim.
	var pvcs corev1.PersistentVolumeClaimList
	_ = k8s.List(context.Background(), &pvcs, client.InNamespace(h.ns))
	for i := range pvcs.Items {
		if p := &pvcs.Items[i]; !p.DeletionTimestamp.IsZero() {
			p.Finalizers = nil
			_ = k8s.Update(context.Background(), p)
		}
	}
	f := h.fake
	f.mu.Lock()
	defer f.mu.Unlock()
	byName := map[string]corev1.Pod{}
	for _, p := range pods.Items {
		byName[p.Name] = p
	}
	if len(f.members) == 0 {
		for _, p := range pods.Items {
			if slices.Contains(p.Spec.Containers[0].Args, "--initial-cluster-state=new") {
				f.nextID++
				f.members = append(f.members, &fakeMember{id: f.nextID, name: p.Name})
			}
		}
		if len(f.members) > 0 {
			f.leader = f.members[0].id
		}
	}
	for _, m := range f.members {
		p, ok := byName[m.name]
		m.up = ok && !f.down[m.name]
		if ok {
			m.version = imgRE.FindStringSubmatch(p.Spec.Containers[0].Image)[1]
		}
	}
	if !f.quorumOK() {
		return
	}
	for _, m := range f.members {
		if m.id == f.leader && m.up {
			return
		}
	}
	for _, m := range f.members { // the lowest-numbered voting member that is up wins
		if m.up && !m.learner {
			f.leader = m.id
			return
		}
	}
}

func (h *harness) once() {
	h.t.Helper()
	h.kubelet()
	h.clock = h.clock.Add(11 * time.Second)
	if _, err := h.r.Reconcile(context.Background(), ctrl.Request{NamespacedName: client.ObjectKey{Namespace: h.ns, Name: h.name}}); err != nil {
		h.t.Fatalf("reconcile: %v", err)
	}
}

func (h *harness) get() *EtcdCluster {
	var c EtcdCluster
	if err := k8s.Get(context.Background(), client.ObjectKey{Namespace: h.ns, Name: h.name}, &c); err != nil {
		h.t.Fatal(err)
	}
	return &c
}

func (h *harness) update(f func(*EtcdCluster)) {
	h.t.Helper()
	c := h.get()
	f(c)
	if err := k8s.Update(context.Background(), c); err != nil {
		h.t.Fatal(err)
	}
}

// until reconciles until cond holds, up to 60 passes.
func (h *harness) until(what string, cond func() bool) {
	h.t.Helper()
	for range 60 {
		h.once()
		if cond() {
			return
		}
	}
	h.t.Fatalf("gave up waiting for %s; log: %v; step: %s", what, h.fake.logCopy(), h.get().Status.Step)
}

func (h *harness) voting() int {
	h.fake.mu.Lock()
	defer h.fake.mu.Unlock()
	n := 0
	for _, m := range h.fake.members {
		if !m.learner {
			n++
		}
	}
	return n
}

func (h *harness) pods() []string {
	var pods corev1.PodList
	_ = k8s.List(context.Background(), &pods, client.InNamespace(h.ns))
	var out []string
	for _, p := range pods.Items {
		out = append(out, p.Name)
	}
	slices.Sort(out)
	return out
}

func indexOf(t *testing.T, log []string, s string) int {
	t.Helper()
	i := slices.Index(log, s)
	if i < 0 {
		t.Fatalf("%q is not in %v", s, log)
	}
	return i
}

func (h *harness) pdbMin() int32 {
	var p policyv1.PodDisruptionBudget
	if err := k8s.Get(context.Background(), client.ObjectKey{Namespace: h.ns, Name: h.name}, &p); err != nil {
		h.t.Fatal(err)
	}
	return p.Spec.MinAvailable.IntVal
}

func TestBootstrapScaleUpAndSafeScaleDown(t *testing.T) {
	h := newHarness(t, 3)
	h.until("three healthy members", func() bool { return h.get().Status.Bootstrapped && len(h.get().Status.Members) == 3 })
	var p corev1.Pod
	_ = k8s.Get(context.Background(), client.ObjectKey{Namespace: h.ns, Name: "etcd-0"}, &p)
	args := strings.Join(p.Spec.Containers[0].Args, " ")
	if !strings.Contains(args, "--initial-cluster-state=new") || !strings.Contains(args, "etcd-2=https://etcd-2.etcd."+h.ns+".svc:2380") {
		t.Fatalf("bootstrap args: %s", args)
	}
	if h.pdbMin() != 2 {
		t.Fatalf("PDB minAvailable %d, want 2", h.pdbMin())
	}

	// 3 to 5: one learner at a time, promoted before the next is added.
	h.update(func(c *EtcdCluster) { c.Spec.Replicas = 5 })
	h.until("five voting members", func() bool { return h.voting() == 5 })
	want := []string{"add-learner etcd-3", "promote etcd-3", "add-learner etcd-4", "promote etcd-4"}
	if got := h.fake.logCopy(); !slices.Equal(got, want) {
		t.Fatalf("log %v, want %v", got, want)
	}
	t.Logf("3 to 5: %s", strings.Join(h.fake.logCopy(), ", "))
	if h.fake.maxLearn != 1 {
		t.Fatalf("up to %d learners at once", h.fake.maxLearn)
	}
	h.once()
	if h.pdbMin() != 3 {
		t.Fatalf("PDB minAvailable %d, want 3 for five members", h.pdbMin())
	}

	// Two members stop answering. Scale-down to three must be refused, and say why.
	h.fake.down["etcd-1"], h.fake.down["etcd-2"] = true, true
	h.fake.log = nil
	h.update(func(c *EtcdCluster) { c.Spec.Replicas = 3 })
	for range 3 {
		h.once()
	}
	b := meta.FindStatusCondition(h.get().Status.Conditions, "Blocked")
	if b == nil || b.Status != metav1.ConditionTrue || b.Reason != "ScaleDownUnsafe" ||
		b.Message != "removing etcd-4 would leave 2 healthy of 4 members; quorum for 4 is 3" {
		t.Fatalf("Blocked condition: %+v", b)
	}
	t.Logf("refused: %s: %s", b.Reason, b.Message)
	if len(h.fake.logCopy()) != 0 {
		t.Fatalf("the operator acted while refusing: %v", h.fake.logCopy())
	}

	// The members come back: the same request now goes through, member first.
	delete(h.fake.down, "etcd-1")
	delete(h.fake.down, "etcd-2")
	h.until("three members and their volumes", func() bool { return h.voting() == 3 && len(h.pods()) == 3 && h.get().Status.Step == "" })
	log := h.fake.logCopy()
	for _, m := range []string{"etcd-4", "etcd-3"} {
		if indexOf(t, log, "remove "+m) > indexOf(t, log, "delete-pod "+m) {
			t.Fatalf("%s: the Pod was deleted before the member was removed: %v", m, log)
		}
	}
	t.Logf("5 to 3: %s", strings.Join(log, ", "))
	var pvcs corev1.PersistentVolumeClaimList
	_ = k8s.List(context.Background(), &pvcs, client.InNamespace(h.ns))
	for _, p := range pvcs.Items {
		if p.Name == "data-etcd-3" || p.Name == "data-etcd-4" {
			t.Fatalf("volume %s was left behind", p.Name)
		}
	}

	// Growing again must not hand a removed member's name to a new one.
	h.fake.log = nil
	h.update(func(c *EtcdCluster) { c.Spec.Replicas = 5 })
	h.until("five members again", func() bool { return h.voting() == 5 })
	if got := h.fake.logCopy(); !slices.Equal(got, []string{"add-learner etcd-5", "promote etcd-5", "add-learner etcd-6", "promote etcd-6"}) {
		t.Fatalf("names reused after a scale-down: %v", got)
	}
	t.Logf("3 to 5 again: %s", strings.Join(h.fake.logCopy(), ", "))
}

func TestReplaceMemberWhoseVolumeIsGone(t *testing.T) {
	h := newHarness(t, 3)
	h.until("three members", func() bool { return len(h.get().Status.Members) == 3 })
	ctx := context.Background()
	_ = k8s.Delete(ctx, &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "etcd-1", Namespace: h.ns}})
	_ = k8s.Delete(ctx, &corev1.PersistentVolumeClaim{ObjectMeta: metav1.ObjectMeta{Name: "data-etcd-1", Namespace: h.ns}})
	h.until("etcd-3 promoted", func() bool { return slices.Contains(h.fake.logCopy(), "promote etcd-3") })
	want := []string{"remove etcd-1", "add-learner etcd-3", "promote etcd-3"}
	if got := h.fake.logCopy(); !slices.Equal(got, want) {
		t.Fatalf("log %v, want %v", got, want)
	}
	t.Logf("replace etcd-1: %s", strings.Join(h.fake.logCopy(), ", "))
	if got := h.pods(); !slices.Equal(got, []string{"etcd-0", "etcd-2", "etcd-3"}) {
		t.Fatalf("pods %v", got)
	}
	if err := k8s.Get(ctx, client.ObjectKey{Namespace: h.ns, Name: "data-etcd-1"}, &corev1.PersistentVolumeClaim{}); !apierrors.IsNotFound(err) {
		t.Fatalf("the old volume name came back: %v", err)
	}
}

func TestRollingUpgradeLeaderLast(t *testing.T) {
	h := newHarness(t, 3)
	h.until("three members", func() bool { return len(h.get().Status.Members) == 3 })
	leader := h.fake.byID(h.fake.leader)

	// Two minors ahead: refused, and no Pod is touched.
	h.update(func(c *EtcdCluster) { c.Spec.Image, c.Spec.Version = img37, "3.8.0" })
	h.once()
	h.once()
	if b := meta.FindStatusCondition(h.get().Status.Conditions, "Blocked"); b == nil || b.Reason != "UpgradeUnsupported" || len(h.fake.logCopy()) != 0 {
		t.Fatalf("want UpgradeUnsupported and no action, got %+v and %v", b, h.fake.logCopy())
	}

	h.update(func(c *EtcdCluster) { c.Spec.Version = "3.7.0" })
	h.until("every member on 3.7", func() bool {
		for _, m := range h.get().Status.Members {
			if m.Version != "3.7.0" || !m.Healthy {
				return false
			}
		}
		return len(h.get().Status.Members) == 3 && h.get().Status.Step == ""
	})
	log := h.fake.logCopy()
	var updates []string
	for _, l := range log {
		if strings.HasPrefix(l, "update-image ") {
			updates = append(updates, strings.TrimPrefix(l, "update-image "))
		}
	}
	if len(updates) != 3 || updates[2] != leader {
		t.Fatalf("updates %v: the first leader %s must come last; log %v", updates, leader, log)
	}
	t.Logf("upgrade order (first leader %s): %s", leader, strings.Join(log, ", "))
	if indexOf(t, log, "move-leader to "+updates[0]) > indexOf(t, log, "update-image "+leader) {
		t.Fatalf("leadership moved after the leader was upgraded: %v", log)
	}
}

// The operator is replaced between two passes of a scale-up, and again between
// the removal of a member and the deletion of its Pod. Each new one has only
// what etcd, the API server and the status show.
func TestNewOperatorFinishesWhatTheOldOneStarted(t *testing.T) {
	h := newHarness(t, 3)
	h.until("three members", func() bool { return len(h.get().Status.Members) == 3 })
	h.update(func(c *EtcdCluster) { c.Spec.Replicas = 5 })
	h.until("a learner is added", func() bool { return slices.Contains(h.fake.logCopy(), "add-learner etcd-3") })
	if len(h.pods()) != 3 {
		t.Fatalf("the Pod for the learner exists already: %v", h.pods())
	}
	t.Logf("operator replaced after: %s", strings.Join(h.fake.logCopy(), ", "))
	h.r = h.newReconciler() // the operator dies and a new one starts
	h.until("five members", func() bool { return h.voting() == 5 })
	if n := count(h.fake.logCopy(), "add-learner etcd-3"); n != 1 {
		t.Fatalf("etcd-3 was added %d times: %v", n, h.fake.logCopy())
	}

	h.update(func(c *EtcdCluster) { c.Spec.Replicas = 3 })
	h.until("a member is removed", func() bool { return slices.Contains(h.fake.logCopy(), "remove etcd-4") })
	if !slices.Contains(h.pods(), "etcd-4") {
		t.Fatalf("the Pod went with the removal: %v", h.pods())
	}
	h.r = h.newReconciler()
	t.Logf("operator replaced after: %s", strings.Join(h.fake.logCopy(), ", "))
	h.until("three members", func() bool { return h.voting() == 3 && len(h.pods()) == 3 })
	log := h.fake.logCopy()
	if indexOf(t, log, "remove etcd-4") > indexOf(t, log, "delete-pod etcd-4") {
		t.Fatalf("order: %v", log)
	}
}

func count(l []string, s string) int {
	n := 0
	for _, x := range l {
		if x == s {
			n++
		}
	}
	return n
}
