package gateway

import (
	"context"
	"errors"
	"net"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	discoveryv1 "k8s.io/api/discovery/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/cache"
)

// Backend is one model server.
type Backend struct {
	Addr string // host:port
	Pod  string // for logs: a name is safe to publish, an address may not be
}

// Endpoints is the set of model servers, built from every EndpointSlice of one
// Service. The control plane splits a Service's endpoints over several slices,
// so the set is kept per slice and joined when it is read.
type Endpoints struct {
	mu     sync.RWMutex
	slices map[string]*discoveryv1.EndpointSlice
	next   atomic.Uint64
}

// NewEndpoints returns an empty set.
func NewEndpoints() *Endpoints {
	return &Endpoints{slices: map[string]*discoveryv1.EndpointSlice{}}
}

var errNoBackend = errors.New("no model server is ready")

// Pick returns a backend in turn, skipping the ones named in avoid.
func (e *Endpoints) Pick(avoid ...string) (Backend, error) {
	all := slices.DeleteFunc(e.List(), func(b Backend) bool { return slices.Contains(avoid, b.Addr) })
	if len(all) == 0 {
		return Backend{}, errNoBackend
	}
	return all[e.next.Add(1)%uint64(len(all))], nil
}

// List returns the backends to use now. A ready endpoint is one that is serving
// and not terminating. A terminating one is leaving, so it gets no new request,
// unless nothing is ready and it still says it is serving: then it is better
// than an error, which is also what kube-proxy does.
func (e *Endpoints) List() []Backend {
	e.mu.RLock()
	defer e.mu.RUnlock()
	var ready, draining []Backend
	for _, s := range e.slices {
		port := portNamed(s, "http")
		if port == 0 {
			continue
		}
		for _, ep := range s.Endpoints {
			if len(ep.Addresses) == 0 {
				continue
			}
			b := Backend{Addr: net.JoinHostPort(ep.Addresses[0], strconv.Itoa(port))}
			if ep.TargetRef != nil {
				b.Pod = ep.TargetRef.Name
			}
			c := ep.Conditions
			switch {
			case is(c.Ready, true):
				ready = append(ready, b)
			case is(c.Serving, true) && is(c.Terminating, false):
				draining = append(draining, b)
			}
		}
	}
	if len(ready) == 0 {
		ready = draining
	}
	// An endpoint can appear in two slices for a moment while it is moved.
	slices.SortFunc(ready, func(a, b Backend) int { return strings.Compare(a.Addr, b.Addr) })
	return slices.CompactFunc(ready, func(a, b Backend) bool { return a.Addr == b.Addr })
}

// is reads a condition. The API says a missing value means unknown, and for
// ready and serving a consumer should read unknown as true.
func is(c *bool, unset bool) bool {
	if c == nil {
		return unset
	}
	return *c
}

func portNamed(s *discoveryv1.EndpointSlice, name string) int {
	for _, p := range s.Ports {
		if p.Name != nil && *p.Name == name && p.Port != nil {
			return int(*p.Port)
		}
	}
	return 0
}

// The three handlers below are the whole of "store". The informer gets the
// current objects (a streaming watch, or a list as fallback), watches from
// there, starts again when the watch cannot resume, and calls them.

func (e *Endpoints) put(obj any) {
	if s, ok := obj.(*discoveryv1.EndpointSlice); ok {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.slices[s.Name] = s
	}
}

func (e *Endpoints) delete(obj any) {
	// If the watch was down when the object was deleted, the informer learns it
	// from a new list and sends a tombstone in place of the object. Ignoring it
	// keeps dead addresses in the set for ever.
	if t, ok := obj.(cache.DeletedFinalStateUnknown); ok {
		obj = t.Obj
	}
	if s, ok := obj.(*discoveryv1.EndpointSlice); ok {
		e.mu.Lock()
		defer e.mu.Unlock()
		delete(e.slices, s.Name)
	}
}

// Watch keeps the set current until ctx ends. It returns once the first list
// has been stored, so that a ready gateway has seen the whole list. The list
// can still be empty, and then requests get 503.
func (e *Endpoints) Watch(ctx context.Context, client kubernetes.Interface, namespace, service string) error {
	slicesAPI := client.DiscoveryV1().EndpointSlices(namespace)
	selector := discoveryv1.LabelServiceName + "=" + service
	lw := &cache.ListWatch{
		ListWithContextFunc: func(ctx context.Context, o metav1.ListOptions) (runtime.Object, error) {
			o.LabelSelector = selector
			return slicesAPI.List(ctx, o)
		},
		WatchFuncWithContext: func(ctx context.Context, o metav1.ListOptions) (watch.Interface, error) {
			o.LabelSelector = selector
			return slicesAPI.Watch(ctx, o)
		},
	}
	_, informer := cache.NewInformerWithOptions(cache.InformerOptions{
		// ToListWatcherWithWatchListSemantics lets the fake client in tests say
		// that it cannot stream the initial list.
		ListerWatcher: cache.ToListWatcherWithWatchListSemantics(lw, client),
		ObjectType:    &discoveryv1.EndpointSlice{},
		Handler: cache.ResourceEventHandlerFuncs{
			AddFunc:    e.put,
			UpdateFunc: func(_, obj any) { e.put(obj) },
			DeleteFunc: e.delete,
		},
	})
	go informer.RunWithContext(ctx)
	if !cache.WaitForCacheSync(ctx.Done(), informer.HasSynced) {
		return errors.New("the endpoint list did not arrive")
	}
	return nil
}
