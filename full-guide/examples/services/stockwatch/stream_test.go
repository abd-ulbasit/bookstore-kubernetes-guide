package stockwatch

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	pb "github.com/bookstore/services/stockwatch/gen/bookstore/stockwatch/v1"
)

// These run in a synctest bubble, where time is fake: an hour passes at once
// and the result does not depend on how busy the machine is.

func TestStreamEndsAtTheMaximumAge(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		svc := NewService(open(t, Options{}), time.Hour)
		ctx, cancel := context.WithTimeoutCause(t.Context(), time.Hour, errTooOld)
		defer cancel()
		start := time.Now()

		err := svc.watch(ctx, &pb.WatchStockRequest{}, func(Message) error { return nil })

		if status.Code(err) != codes.Unavailable || time.Since(start) != time.Hour {
			t.Fatalf("after %s: %v", time.Since(start), err)
		}
	})
}

func TestDrainEndsAStreamThatWouldNeverEnd(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		svc := NewService(open(t, Options{}), 0)
		done := make(chan error)
		go func() {
			done <- svc.watch(t.Context(), &pb.WatchStockRequest{}, func(Message) error { return nil })
		}()
		synctest.Wait() // the stream is now waiting for a change
		select {
		case err := <-done:
			t.Fatalf("ended by itself: %v", err)
		case <-time.After(24 * time.Hour):
		}

		svc.Drain()

		if err := <-done; status.Code(err) != codes.Unavailable {
			t.Fatal(err)
		}
	})
}

// A reader that takes a second for each message gets the latest value, not a
// backlog that grows.
func TestSlowReaderSeesRecentValues(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		store := open(t, Options{Policy: Latest})
		apply(t, store, "a")
		ctx, cancel := context.WithCancel(t.Context())
		var last uint64
		received := 0
		done := make(chan error)
		go func() {
			done <- NewService(store, 0).watch(ctx, &pb.WatchStockRequest{}, func(m Message) error {
				time.Sleep(time.Second)
				last, received = m.Change.Revision, received+1
				return nil
			})
		}()
		for range 100 {
			time.Sleep(100 * time.Millisecond)
			apply(t, store, "a")
		}
		time.Sleep(5 * time.Second)
		cancel()
		<-done
		if last != 101 || received > 15 {
			t.Fatalf("last revision %d after %d messages", last, received)
		}
	})
}

// A stream that is already past its deadline sends nothing, also under lockstep,
// where Subscribe itself sends the snapshot.
func TestAnExpiredStreamSendsNothing(t *testing.T) {
	for _, policy := range []SlowPolicy{Latest, Lockstep} {
		store := open(t, Options{Policy: policy})
		apply(t, store, "a")
		ctx, cancel := context.WithDeadlineCause(t.Context(), time.Now().Add(-time.Second), errTooOld)
		sent := 0
		err := NewService(store, 0).watch(ctx, &pb.WatchStockRequest{}, func(Message) error {
			sent++
			return nil
		})
		cancel()
		if status.Code(err) != codes.Unavailable || sent != 0 {
			t.Errorf("%s: sent %d: %v", policy, sent, err)
		}
	}
}

// The deadline also holds inside a batch of queued changes, so a slow reader
// receives nothing after it.
func TestAQueuedBatchStopsAtTheDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		store := open(t, Options{Policy: End, Queue: 1000})
		apply(t, store, "a")
		deadline := time.Now().Add(4500 * time.Millisecond) // between two sends
		ctx, cancel := context.WithDeadlineCause(t.Context(), deadline, errTooOld)
		defer cancel()
		sent, late := 0, 0
		done := make(chan error)
		go func() {
			done <- NewService(store, 0).watch(ctx, &pb.WatchStockRequest{}, func(Message) error {
				if !time.Now().Before(deadline) {
					late++
				}
				time.Sleep(time.Second)
				sent++
				return nil
			})
		}()
		synctest.Wait() // the snapshot is being sent
		for range 100 {
			apply(t, store, "a")
		}
		if err := <-done; status.Code(err) != codes.Unavailable || sent < 2 || late != 0 {
			t.Fatalf("sent %d, %d after the deadline: %v", sent, late, err)
		}
	})
}
