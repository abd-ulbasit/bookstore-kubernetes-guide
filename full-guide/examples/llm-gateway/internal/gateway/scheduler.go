package gateway

import (
	"context"
	"errors"
	"slices"
	"sync"
	"time"
)

var (
	errTenantFull = errors.New("this tenant has too many requests waiting") // 429
	errAllFull    = errors.New("the gateway has too many requests waiting") // 503
	errQueueWait  = errors.New("no slot became free in time")               // 503
)

// quantum is the tokens a tenant's deficit grows by on each visit.
const quantum = 256

type waiter struct {
	tenant  string
	cost    int
	ready   chan struct{} // closed when the waiter owns a slot
	granted bool
	queued  bool // it took a turn, so its cost was taken from the deficit
}

// scheduler hands out a fixed number of slots. Waiting requests are kept per
// tenant and served by deficit round robin: each visit adds a quantum of
// tokens to the tenant's deficit, and its oldest request runs once the deficit
// covers the request's estimated cost. A tenant that sends long requests is
// therefore served less often, not more.
type scheduler struct {
	mu      sync.Mutex
	free    int
	waiting int
	queues  map[string][]*waiter
	ring    []string // tenants with a waiter, in visiting order
	deficit map[string]int

	queueLen, maxWaiting int
	fifo                 bool // the broken variant: one queue for everyone
}

func newScheduler(c Config) *scheduler {
	return &scheduler{
		free: c.Slots, queueLen: c.QueueLen, maxWaiting: c.MaxWaiting,
		queues: map[string][]*waiter{}, deficit: map[string]int{}, fifo: c.broken(FIFO),
	}
}

// acquire waits for a slot. The caller must call release once, with the tokens
// the request really cost.
func (s *scheduler) acquire(ctx context.Context, tenant string, cost int, wait time.Duration) (release func(actual int), err error) {
	queue := tenant
	if s.fifo {
		queue = ""
	}
	w := &waiter{tenant: tenant, cost: cost, ready: make(chan struct{})}

	s.mu.Lock()
	// A free slot with nobody waiting needs no queue at all.
	if s.free > 0 && s.waiting == 0 {
		s.free--
		s.mu.Unlock()
		return s.releaser(w), nil
	}
	mine := 0
	for _, q := range s.queues[queue] {
		if q.tenant == tenant {
			mine++
		}
	}
	switch {
	case mine >= s.queueLen:
		err = errTenantFull
	case s.waiting >= s.maxWaiting:
		err = errAllFull
	}
	if err != nil {
		s.mu.Unlock()
		return nil, err
	}
	if len(s.queues[queue]) == 0 {
		s.ring = append(s.ring, queue)
	}
	s.queues[queue] = append(s.queues[queue], w)
	s.waiting++
	s.dispatch()
	s.mu.Unlock()

	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-w.ready:
		return s.releaser(w), nil
	case <-timer.C:
		err = errQueueWait
	case <-ctx.Done():
		err = context.Cause(ctx)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if w.granted { // the slot arrived while we were giving up: hand it on
		s.free++
		if w.queued { // nothing ran, so the tenant gets its turn's cost back
			s.deficit[w.tenant] += w.cost
			if len(s.queues[w.tenant]) == 0 {
				s.deficit[w.tenant] = min(s.deficit[w.tenant], 0)
			}
		}
	} else {
		s.remove(queue, w)
	}
	s.dispatch()
	return nil, err
}

func (s *scheduler) releaser(w *waiter) func(int) {
	var once sync.Once
	return func(actual int) {
		once.Do(func() { s.release(w, actual) })
	}
}

func (s *scheduler) release(w *waiter, actual int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.free++
	// The estimate assumed max_tokens. Give back what was not used, or
	// charge what went over, to this tenant's turn.
	if !s.fifo && w.queued {
		s.deficit[w.tenant] += w.cost - actual
		if len(s.queues[w.tenant]) == 0 {
			// An idle tenant keeps its debt and loses its credit, or it
			// could save up turns while sending nothing.
			s.deficit[w.tenant] = min(s.deficit[w.tenant], 0)
		}
	}
	s.dispatch()
}

// dispatch gives free slots to waiters. The caller holds mu.
func (s *scheduler) dispatch() {
	for s.free > 0 && s.waiting > 0 {
		name := s.ring[0]
		head := s.queues[name][0]
		if !s.fifo && s.deficit[name] < head.cost {
			s.deficit[name] += quantum
			s.ring = append(s.ring[1:], name) // next tenant's turn
			continue
		}
		if !s.fifo {
			s.deficit[name] -= head.cost
			head.queued = true
		}
		s.remove(name, head)
		s.free--
		head.granted = true
		close(head.ready)
	}
}

func (s *scheduler) remove(queue string, w *waiter) {
	i := slices.Index(s.queues[queue], w)
	if i < 0 {
		return
	}
	s.queues[queue] = slices.Delete(s.queues[queue], i, i+1)
	s.waiting--
	if len(s.queues[queue]) == 0 {
		s.ring = slices.DeleteFunc(s.ring, func(n string) bool { return n == queue })
		s.deficit[queue] = min(s.deficit[queue], 0)
	}
}
