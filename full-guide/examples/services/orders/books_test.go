package main

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

// slowLoad takes 50ms and counts how often it ran.
func slowLoad(calls *atomic.Int64) func(context.Context, int) (book, error) {
	return func(ctx context.Context, id int) (book, error) {
		calls.Add(1)
		select {
		case <-time.After(50 * time.Millisecond):
			return book{ID: id}, nil
		case <-ctx.Done():
			return book{}, ctx.Err()
		}
	}
}

func TestBookCacheCoalesces(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var calls atomic.Int64
		c := newBookCache(slowLoad(&calls), time.Minute, time.Second)
		var wg sync.WaitGroup
		for range 100 {
			wg.Go(func() {
				if _, err := c.get(t.Context(), 7); err != nil {
					t.Error(err)
				}
			})
		}
		wg.Wait()
		if calls.Load() != 1 {
			t.Fatalf("100 callers made %d loads", calls.Load())
		}

		time.Sleep(47 * time.Second) // younger than ttl minus the jitter
		if _, err := c.get(t.Context(), 7); err != nil || calls.Load() != 1 {
			t.Fatalf("entry expired early: %d loads, %v", calls.Load(), err)
		}
		time.Sleep(14 * time.Second) // older than ttl
		if _, err := c.get(t.Context(), 7); err != nil || calls.Load() != 2 {
			t.Fatalf("entry did not expire: %d loads, %v", calls.Load(), err)
		}
	})
}

func TestJitter(t *testing.T) {
	seen := map[time.Duration]bool{}
	for range 100 {
		d := jitter(time.Minute)
		if d <= 48*time.Second || d > time.Minute {
			t.Fatalf("jitter(1m) = %s", d)
		}
		seen[d] = true
	}
	if len(seen) < 2 {
		t.Fatal("jitter returns one value, so entries would expire together")
	}
}

// The trap of coalescing: without WithoutCancel, the first caller hanging up
// would fail everyone who shares its load.
func TestBookCacheFirstCallerGivesUp(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var calls atomic.Int64
		c := newBookCache(slowLoad(&calls), time.Minute, time.Second)
		first, cancel := context.WithCancel(t.Context())
		firstErr := make(chan error)
		go func() {
			_, err := c.get(first, 7)
			firstErr <- err
		}()
		synctest.Wait() // the first caller has started the load

		second := make(chan error)
		go func() {
			_, err := c.get(t.Context(), 7)
			second <- err
		}()
		synctest.Wait()
		cancel()

		if err := <-firstErr; !errors.Is(err, context.Canceled) {
			t.Fatalf("first caller: %v", err)
		}
		// loads is what shutdown joins: it must cover the load the first
		// caller walked away from.
		if err := <-second; err != nil {
			t.Fatalf("second caller inherited the first one's cancellation: %v", err)
		}
		c.loads.Wait()
	})
}
