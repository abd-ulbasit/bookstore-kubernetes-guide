package main

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"
)

// Inside synctest time is fake: it advances only when every goroutine of the
// test is blocked, so the waits below are exact and take no real time.
func TestLimiter(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		l := newLimiter(1, 1, 100*time.Millisecond)
		release, err := l.acquire(t.Context())
		if err != nil {
			t.Fatal(err)
		}

		queued := make(chan error)
		start := time.Now()
		go func() {
			_, err := l.acquire(t.Context())
			queued <- err
		}()
		synctest.Wait() // the goroutine is now in the queue

		if _, err := l.acquire(t.Context()); !errors.Is(err, errOverloaded) || time.Since(start) != 0 {
			t.Fatalf("with a full queue: %v after %s, want an immediate refusal", err, time.Since(start))
		}
		if err := <-queued; !errors.Is(err, errOverloaded) || time.Since(start) != 100*time.Millisecond {
			t.Fatalf("queued caller: %v after %s", err, time.Since(start))
		}

		release()
		ctx, cancel := context.WithCancel(t.Context())
		release, err = l.acquire(ctx)
		if err != nil {
			t.Fatalf("after release: %v", err)
		}
		cancel()
		if _, err := l.acquire(ctx); !errors.Is(err, context.Canceled) {
			t.Fatalf("cancelled caller: %v", err)
		}
		release()
	})
}
