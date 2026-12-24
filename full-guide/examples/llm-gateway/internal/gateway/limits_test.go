package gateway

import (
	"context"
	"errors"
	"io"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"
)

func TestQueueLimits(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Slots, cfg.QueueLen, cfg.MaxWaiting = 1, 2, 3
		s := newScheduler(cfg)
		held, _ := s.acquire(t.Context(), "batch", 10, time.Second)
		var errs []error
		var mu sync.Mutex
		ask := func(tenant string) {
			go func() {
				_, err := s.acquire(t.Context(), tenant, 10, time.Second)
				mu.Lock()
				errs = append(errs, err)
				mu.Unlock()
			}()
			synctest.Wait()
		}
		for _, tenant := range []string{"batch", "batch", "batch", "chat", "chat"} {
			ask(tenant)
		}
		refused := func() []error { mu.Lock(); defer mu.Unlock(); return slices.Clone(errs) }
		if errs := refused(); len(errs) != 2 || !errors.Is(errs[0], errTenantFull) || !errors.Is(errs[1], errAllFull) {
			t.Fatalf("refusals %v", errs)
		}
		time.Sleep(2 * time.Second)
		synctest.Wait()
		if errs := refused(); len(errs) != 5 || !errors.Is(errs[4], errQueueWait) || s.waiting != 0 {
			t.Fatalf("after the queue wait %v, waiting %d", errs, s.waiting)
		}
		held(10)
		held(10) // releasing twice must not create a slot
		if s.free != 1 {
			t.Fatalf("free %d", s.free)
		}
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		blocked, _ := s.acquire(t.Context(), "batch", 1, time.Second)
		if _, err := s.acquire(ctx, "chat", 1, time.Second); !errors.Is(err, context.Canceled) {
			t.Fatal(err)
		}
		blocked(1)
	})
}

// One tenant queues eight long requests, then another queues eight short ones.
// waits returns how long the short ones waited in total.
func waits(t *testing.T, broken string) (short time.Duration) {
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Slots, cfg.Broken = 1, broken
		s := newScheduler(cfg)
		var mu sync.Mutex
		var wg sync.WaitGroup
		run := func(tenant string, cost int, took time.Duration) {
			wg.Go(func() {
				start := time.Now()
				release, err := s.acquire(t.Context(), tenant, cost, time.Hour)
				if err != nil {
					t.Error(err)
					return
				}
				if tenant == "chat" {
					mu.Lock()
					short += time.Since(start)
					mu.Unlock()
				}
				time.Sleep(took)
				release(cost)
			})
			synctest.Wait()
		}
		for range 8 {
			run("batch", 1000, 10*time.Second)
		}
		for range 8 {
			run("chat", 20, 100*time.Millisecond)
		}
		wg.Wait()
	})
	return short
}

func TestFairByTokens(t *testing.T) {
	fifo, fair := waits(t, FIFO), waits(t, "")
	if fifo < 8*80*time.Second || fair > 8*12*time.Second {
		t.Errorf("short requests waited %v first come first served, %v fair", fifo, fair)
	}
}

func TestDeficitTakesTheRealCost(t *testing.T) {
	cfg := Defaults()
	cfg.Slots = 1
	synctest.Test(t, func(t *testing.T) {
		s := newScheduler(cfg)
		first, _ := s.acquire(t.Context(), "x", 1, time.Second)
		var second func(int)
		go func() { second, _ = s.acquire(t.Context(), "batch", 100, time.Second) }()
		synctest.Wait()
		first(1)
		synctest.Wait()
		second(5000) // it cost far more than its estimate
		if s.deficit["batch"] > -4000 {
			t.Errorf("deficit %d, want the overrun charged", s.deficit["batch"])
		}
	})
}

// A waiter that gives up just as it is granted a slot must hand the slot on
// and give the tenant back the cost of the turn it did not use.
func TestSlotGrantedToAWaiterThatLeaves(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Slots = 1
		s := newScheduler(cfg)
		if _, err := s.acquire(t.Context(), "x", 1, time.Hour); err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		var gotErr error
		go func() { _, gotErr = s.acquire(ctx, "batch", 10, time.Hour) }()
		synctest.Wait()
		// Two more of the same tenant, so that its queue does not empty and
		// clamp the deficit.
		later, stop := context.WithCancel(t.Context())
		defer stop()
		for range 2 {
			go s.acquire(later, "batch", 10, time.Hour)
			synctest.Wait()
		}
		s.mu.Lock()
		cancel()     // the waiter wakes to give up ...
		s.free++     // ... while the held slot is released
		s.dispatch() // and granted to it before it can take the lock
		s.mu.Unlock()
		synctest.Wait()
		s.mu.Lock()
		defer s.mu.Unlock()
		// The next waiter got the slot and paid 10 of one quantum.
		if gotErr == nil || s.free != 0 || s.waiting != 1 || s.deficit["batch"] != quantum-10 {
			t.Errorf("err %v, free %d, waiting %d, deficit %d", gotErr, s.free, s.waiting, s.deficit["batch"])
		}
	})
}

func TestIdleTenantKeepsNoCredit(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Slots = 1
		s := newScheduler(cfg)
		first, _ := s.acquire(t.Context(), "x", 1, time.Hour)
		var second func(int)
		go func() { second, _ = s.acquire(t.Context(), "batch", 100, time.Hour) }()
		synctest.Wait()
		first(1)
		synctest.Wait()
		if d := s.deficit["batch"]; d > 0 {
			t.Errorf("deficit %d once the queue emptied", d)
		}
		second(0) // the whole estimate comes back
		if d := s.deficit["batch"]; d > 0 {
			t.Errorf("deficit %d after an idle tenant's refund", d)
		}
	})
}

// admitted sends twenty requests at once against a budget that fits three.
func admitted(t *testing.T, broken string) (n int) {
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Slots, cfg.Budget, cfg.Broken = 100, 350, broken
		g, _ := newTest(cfg, &model{first: time.Second, pieces: 100, usage: true}, io.Discard)
		var mu sync.Mutex
		var wg sync.WaitGroup
		for range 20 {
			wg.Go(func() {
				c := newClient()
				c.status = 200
				serve(g, c, post(t.Context(), "chat", 100))
				if c.status == 200 {
					mu.Lock()
					n++
					mu.Unlock()
				} else if c.header.Get("Retry-After") == "" || c.status != 429 {
					t.Errorf("refused with %d %v", c.status, c.header)
				}
			})
		}
		wg.Wait()
	})
	return n
}

func TestBudgetIsReservedBeforeTheCall(t *testing.T) {
	if n := admitted(t, ""); n != 3 {
		t.Errorf("admitted %d, want 3", n)
	}
	if n := admitted(t, CheckThenBill); n != 20 {
		t.Errorf("broken variant admitted %d, want all 20", n)
	}
}

func TestCutAnswerIsCharged(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		g, _ := newTest(Defaults(), &model{gap: time.Second, pieces: 100}, io.Discard)
		ctx, leave := context.WithTimeout(t.Context(), 10*time.Second)
		defer leave()
		serve(g, newClient(), post(ctx, "chat", 100))
		if g.sched.free != Defaults().Slots {
			t.Errorf("free %d: the slot was not released", g.sched.free)
		}
		// prompt estimate 4, and the pieces seen before the client left
		if used := g.budget.used["chat"]; used < 13 || used > 16 {
			t.Errorf("charged %d", used)
		}
	})
}
