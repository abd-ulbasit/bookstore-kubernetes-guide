package preflight

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	authv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	storagev1 "k8s.io/api/storage/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/version"
	fakedisco "k8s.io/client-go/discovery/fake"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"bookstore.example/ship-to-customer/internal/release"
)

const manifest = `
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: shop}
spec:
  replicas: 1
  template:
    metadata: {labels: {app: web}}
    spec: {containers: [{name: web, image: "reg.customer:5000/bookstore/web@sha256:aa"}]}
---
apiVersion: batch/v1
kind: Job
metadata: {name: migrate, namespace: shop}
spec:
  template:
    spec: {containers: [{name: m, image: "reg.customer:5000/bookstore/web@sha256:aa"}]}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db, namespace: shop}
spec:
  volumeClaimTemplates: [{metadata: {name: data}}]
  template:
    spec: {containers: [{name: db, image: "reg.customer:5000/bookstore/web@sha256:aa"}]}
`

func input(t *testing.T, registry string) Input {
	t.Helper()
	objs, err := release.Parse([]byte(manifest))
	if err != nil {
		t.Fatal(err)
	}
	return Input{
		Namespace: "shop", Objects: objs, Registry: registry,
		MinVersion: "1.35", MaxVersion: "1.37",
		Need:   release.Totals{CPU: resource.MustParse("1"), Memory: resource.MustParse("1Gi")},
		Images: []Ref{{Repository: "bookstore/web", Digest: "sha256:aa"}},
	}
}

func client(minor string, allow func(verb, res string) bool, objs ...runtime.Object) *fake.Clientset {
	c := fake.NewClientset(objs...)
	c.Discovery().(*fakedisco.FakeDiscovery).FakedServerVersion = &version.Info{Major: "1", Minor: minor, GitVersion: "v1." + minor + ".0"}
	c.PrependReactor("create", "selfsubjectaccessreviews", func(a k8stesting.Action) (bool, runtime.Object, error) {
		r := a.(k8stesting.CreateAction).GetObject().(*authv1.SelfSubjectAccessReview)
		r.Status.Allowed = allow(r.Spec.ResourceAttributes.Verb, r.Spec.ResourceAttributes.Resource)
		return true, r, nil
	})
	// The fake stores dry runs as real Pods, without names. A real server does
	// neither.
	c.PrependReactor("create", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		return true, a.(k8stesting.CreateAction).GetObject(), nil
	})
	return c
}

func node(cpu, mem string) *corev1.Node {
	return &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "n"}, Status: corev1.NodeStatus{Allocatable: corev1.ResourceList{
		corev1.ResourceCPU: resource.MustParse(cpu), corev1.ResourceMemory: resource.MustParse(mem)}}}
}

func registry(t *testing.T) string {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "sha256:aa") {
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(s.Close)
	return s.URL
}

func failed(rs []Result) (names []string) {
	for _, r := range rs {
		if !r.OK {
			names = append(names, r.Check)
			if r.Fix == "" {
				names = append(names, "NO-FIX:"+r.Check)
			}
		}
	}
	return names
}

func TestAllProblemsInOneRun(t *testing.T) {
	quota := &corev1.ResourceQuota{ObjectMeta: metav1.ObjectMeta{Name: "q", Namespace: "shop"}, Status: corev1.ResourceQuotaStatus{
		Hard: corev1.ResourceList{"requests.memory": resource.MustParse("512Mi")},
		Used: corev1.ResourceList{"requests.memory": resource.MustParse("0")}}}
	c := client("37", func(_, res string) bool { return res != "jobs" }, node("4", "8Gi"), quota)
	got := failed(Run(context.Background(), c, input(t, registry(t))))
	if want := "storageclass room rights"; strings.Join(got, " ") != want {
		t.Fatalf("failed checks %v, want %q", got, want)
	}
}

func TestCleanCluster(t *testing.T) {
	c := client("36", func(_, _ string) bool { return true }, node("4", "8Gi"), defaultClass("standard"))
	if got := failed(Run(context.Background(), c, input(t, registry(t)))); len(got) != 0 {
		t.Fatalf("failed checks %v", got)
	}
}

func TestOldVersionMissingImage(t *testing.T) {
	c := client("30", func(_, _ string) bool { return true }, node("4", "8Gi"))
	in := input(t, registry(t))
	in.Images = append(in.Images, Ref{Repository: "bookstore/web", Digest: "sha256:bb"}) // one the registry lacks
	got := strings.Join(failed(Run(context.Background(), c, in)), " ")
	if want := "version storageclass registry"; got != want {
		t.Fatalf("failed checks %q, want %q", got, want)
	}
}

// The preflight must leave the cluster as it found it: the only writes are
// access reviews, which store nothing, and dry runs.
func TestWritesNothing(t *testing.T) {
	c := client("36", func(_, _ string) bool { return true }, node("4", "8Gi"))
	Run(context.Background(), c, input(t, registry(t)))
	for _, a := range c.Actions() {
		switch v := a.GetVerb(); v {
		case "get", "list":
		case "create":
			if a.GetResource().Resource == "selfsubjectaccessreviews" {
				continue
			}
			o := a.(k8stesting.CreateActionImpl).GetCreateOptions()
			if len(o.DryRun) != 1 || o.DryRun[0] != metav1.DryRunAll {
				t.Errorf("create %s without dry run", a.GetResource().Resource)
			}
		default:
			t.Errorf("preflight used the verb %s", v)
		}
	}
}

// A StatefulSet's claim templates become volumes only when its controller
// makes the Pod. The dry run has to add them, or a good StatefulSet is refused.
func TestDryRunAddsClaimedVolumes(t *testing.T) {
	c := client("36", func(_, _ string) bool { return true })
	in := input(t, "")
	objs, err := release.Parse([]byte(`
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db}
spec:
  volumeClaimTemplates: [{metadata: {name: data}}]
  template:
    spec: {containers: [{name: db, image: x, volumeMounts: [{name: data, mountPath: /d}]}]}
`))
	if err != nil {
		t.Fatal(err)
	}
	in.Objects = objs
	Run(context.Background(), c, in)
	for _, a := range c.Actions() {
		if a.GetVerb() == "create" && a.GetResource().Resource == "pods" {
			if v := a.(k8stesting.CreateAction).GetObject().(*corev1.Pod).Spec.Volumes; len(v) != 1 || v[0].Name != "data" {
				t.Fatalf("volumes %v, want one named data", v)
			}
			return
		}
	}
	t.Fatal("no dry run of a Pod")
}

func defaultClass(name string) *storagev1.StorageClass {
	return &storagev1.StorageClass{ObjectMeta: metav1.ObjectMeta{Name: name,
		Annotations: map[string]string{"storageclass.kubernetes.io/is-default-class": "true"}}}
}

func result(t *testing.T, rs []Result, check string) Result {
	t.Helper()
	for _, r := range rs {
		if r.Check == check {
			return r
		}
	}
	t.Fatalf("no check named %s", check)
	return Result{}
}

func allowAll(_, _ string) bool { return true }

// Each of these is one way for a check to pass when it must not.
func TestEachFailureIsSeen(t *testing.T) {
	forbidden := func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("forbidden")
	}
	unknown, err := release.Parse([]byte("apiVersion: v1\nkind: Widget\nmetadata: {name: w}\n"))
	if err != nil {
		t.Fatal(err)
	}
	quota := &corev1.ResourceQuota{ObjectMeta: metav1.ObjectMeta{Name: "q", Namespace: "shop"}, Status: corev1.ResourceQuotaStatus{
		Hard: corev1.ResourceList{"memory": resource.MustParse("512Mi")}}}
	for _, tc := range []struct {
		name, check string
		allow       func(verb, res string) bool
		objs        []runtime.Object
		change      func(*fake.Clientset, *Input)
	}{
		{name: "admission refuses", check: "admission",
			change: func(c *fake.Clientset, _ *Input) { c.PrependReactor("create", "pods", forbidden) }},
		{name: "nodes cannot be listed", check: "room",
			change: func(c *fake.Clientset, _ *Input) { c.PrependReactor("list", "nodes", forbidden) }},
		{name: "unknown kind", check: "rights",
			change: func(_ *fake.Clientset, in *Input) { in.Objects = append(in.Objects, unknown...) }},
		{name: "node too small", check: "room",
			change: func(_ *fake.Clientset, in *Input) { in.Need.Memory = resource.MustParse("16Gi") }},
		{name: "quota under the alias memory", check: "room", objs: []runtime.Object{quota}},
		{name: "quota partly used", check: "room", objs: []runtime.Object{&corev1.ResourceQuota{
			ObjectMeta: metav1.ObjectMeta{Name: "q", Namespace: "shop"}, Status: corev1.ResourceQuotaStatus{
				Hard: corev1.ResourceList{"requests.memory": resource.MustParse("2Gi")},
				Used: corev1.ResourceList{"requests.memory": resource.MustParse("1536Mi")}}}}},
		{name: "the only node is unschedulable", check: "room",
			change: func(c *fake.Clientset, _ *Input) {
				n := node("4", "8Gi")
				n.Spec.Unschedulable = true
				c.PrependReactor("list", "nodes", func(k8stesting.Action) (bool, runtime.Object, error) {
					return true, &corev1.NodeList{Items: []corev1.Node{*n}}, nil
				})
			}},
		{name: "no create on secrets", check: "rights",
			allow: func(verb, res string) bool { return res != "secrets" || verb != "create" }},
		{name: "no replicasets", check: "rights",
			allow: func(_, res string) bool { return res != "replicasets" }},
		{name: "no watch on jobs", check: "rights",
			allow: func(verb, res string) bool { return res != "jobs" || verb != "watch" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			allow := tc.allow
			if allow == nil {
				allow = allowAll
			}
			c := client("36", allow, append([]runtime.Object{node("4", "8Gi"), defaultClass("standard")}, tc.objs...)...)
			in := input(t, registry(t))
			if tc.change != nil {
				tc.change(c, &in)
			}
			if r := result(t, Run(context.Background(), c, in), tc.check); r.OK {
				t.Fatalf("%s passed: %s", tc.check, r.Detail)
			}
		})
	}
}

// A claim that names its class needs that class, and no default.
func TestNamedStorageClass(t *testing.T) {
	for class, ok := range map[string]bool{"fast": true, "absent": false} {
		in := input(t, "")
		for i := range in.Objects {
			if len(in.Objects[i].ClaimClasses) > 0 {
				in.Objects[i].ClaimClasses = []*string{&class}
			}
		}
		c := client("36", allowAll, &storagev1.StorageClass{ObjectMeta: metav1.ObjectMeta{Name: "fast"}})
		if r := result(t, Run(context.Background(), c, in), "storageclass"); r.OK != ok {
			t.Errorf("class %s: OK=%t, want %t (%s)", class, r.OK, ok, r.Detail)
		}
	}
}

func TestParseReadsTheClaimedClass(t *testing.T) {
	objs, err := release.Parse([]byte(`
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db}
spec:
  volumeClaimTemplates:
    - {metadata: {name: a}, spec: {storageClassName: fast}}
    - {metadata: {name: b}, spec: {}}
  template:
    spec: {containers: [{name: db, image: x}]}
`))
	if err != nil {
		t.Fatal(err)
	}
	got := objs[0].ClaimClasses
	if len(got) != 2 || got[0] == nil || *got[0] != "fast" || got[1] != nil {
		t.Fatalf("classes %v", got)
	}
}

func TestRegistryThatWantsALogin(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
	}))
	t.Cleanup(s.Close)
	r := result(t, Run(context.Background(), client("36", allowAll), input(t, s.URL)), "registry")
	if r.OK || !strings.Contains(r.Detail, "login") {
		t.Fatalf("OK=%t detail=%q", r.OK, r.Detail)
	}
}
