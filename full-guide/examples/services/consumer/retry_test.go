package consumer

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"
)

// synctest gives the test a fake clock: it moves only when every goroutine in
// the bubble is blocked, so minutes of backoff take no time and are exact.
func TestBackoffIsBounded(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p := Policy{Attempts: 5, Base: time.Second, Cap: 4 * time.Second, Timeout: time.Minute}
		var at []time.Duration
		start := time.Now()
		n, err := p.Do(t.Context(), func(context.Context) error {
			at = append(at, time.Since(start))
			return errors.New("503")
		})
		if n != 5 || err == nil {
			t.Fatalf("attempts %d, err %v", n, err)
		}
		for i, ceiling := range []time.Duration{1, 2, 4, 4} {
			gap, c := at[i+1]-at[i], ceiling*time.Second
			if gap < c/2 || gap > c {
				t.Errorf("gap %d is %v, want between %v and %v", i+1, gap, c/2, c)
			}
		}
	})
}

func TestPermanentErrorIsNotRetried(t *testing.T) {
	p := Policy{Attempts: 5, Base: time.Second, Cap: time.Second, Timeout: time.Second}
	n, _ := p.Do(t.Context(), func(context.Context) error { return Permanent("schema") })
	if n != 1 {
		t.Fatalf("attempts %d", n)
	}
}

func TestAttemptDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p := Policy{Attempts: 2, Base: time.Second, Cap: time.Second, Timeout: 3 * time.Second}
		start := time.Now()
		_, err := p.Do(t.Context(), func(ctx context.Context) error { <-ctx.Done(); return ctx.Err() })
		if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) > 7*time.Second {
			t.Fatalf("err %v after %v", err, time.Since(start))
		}
	})
}

func TestForEverStopsOnlyWithContext(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), time.Hour)
		defer cancel()
		p := Policy{Base: time.Second, Cap: 10 * time.Second, Timeout: time.Second}
		n, _ := p.Do(ctx, func(context.Context) error { return errors.New("503") })
		if n < 300 {
			t.Fatalf("only %d attempts in an hour", n)
		}
	})
}
