package gateway

import (
	"context"
	"slices"
	"testing"
	"time"

	discoveryv1 "k8s.io/api/discovery/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
	"k8s.io/client-go/tools/cache"
)

func addrs(e *Endpoints) []string {
	var out []string
	for _, b := range e.List() {
		out = append(out, b.Addr)
	}
	return out
}

func TestWhichEndpoints(t *testing.T) {
	e := NewEndpoints()
	// two slices of one Service, and one address in both
	e.put(slice("a", endpoint("model-1", true, true, false), endpoint("model-2", false, true, true)))
	e.put(slice("b", endpoint("model-1", true, true, false), endpoint("model-3", true, true, false), endpoint("model-4", false, false, false)))
	if got := addrs(e); !slices.Equal(got, []string{"model-1:8000", "model-3:8000"}) {
		t.Errorf("ready %v", got)
	}
	if b, err := e.Pick("model-1:8000"); err != nil || b.Addr != "model-3:8000" {
		t.Errorf("avoid: %v %v", b, err)
	}
	// nothing ready: one that is leaving and still serving beats an error
	e.delete(slice("b"))
	e.put(slice("a", endpoint("model-2", false, true, true), endpoint("model-5", false, false, true)))
	if got := addrs(e); !slices.Equal(got, []string{"model-2:8000"}) {
		t.Errorf("draining %v", got)
	}
}

func TestTombstone(t *testing.T) {
	e := oneBackend()
	e.delete(cache.DeletedFinalStateUnknown{Key: "m/a", Obj: slice("a")})
	if got := addrs(e); len(got) != 0 {
		t.Errorf("a slice deleted while the watch was down is still used: %v", got)
	}
}

func TestWatch(t *testing.T) {
	other := slice("other", endpoint("database-1", true, true, false))
	other.Labels[discoveryv1.LabelServiceName] = "database"
	client := fake.NewClientset(slice("a", endpoint("model-1", true, true, false)), other)
	e := NewEndpoints()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	if err := e.Watch(ctx, client, "m", "model"); err != nil {
		t.Fatal(err)
	}
	until := func(want ...string) {
		for !slices.Equal(addrs(e), want) {
			if ctx.Err() != nil {
				t.Fatalf("have %v, want %v", addrs(e), want)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	until("model-1:8000")
	api := client.DiscoveryV1().EndpointSlices("m")
	if _, err := api.Create(ctx, slice("b", endpoint("model-2", true, true, false)), metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	until("model-1:8000", "model-2:8000")
	if err := api.Delete(ctx, "a", metav1.DeleteOptions{}); err != nil {
		t.Fatal(err)
	}
	until("model-2:8000")
	// The fake client filters a list by label but not a watch, so check what
	// both asked for.
	const want = discoveryv1.LabelServiceName + "=model"
	seen := 0
	for _, a := range client.Actions() {
		var got string
		switch a := a.(type) {
		case k8stesting.ListAction:
			got = a.GetListRestrictions().Labels.String()
		case k8stesting.WatchAction:
			got = a.GetWatchRestrictions().Labels.String()
		default:
			continue
		}
		seen++
		if got != want {
			t.Errorf("%s asked for %q, want %q", a.GetVerb(), got, want)
		}
	}
	if seen < 2 {
		t.Errorf("saw %d list and watch calls", seen)
	}
}
