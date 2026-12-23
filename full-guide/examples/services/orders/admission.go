package main

import (
	"context"
	"errors"
	"time"
)

var errOverloaded = errors.New("overloaded")

// limiter lets a fixed number of callers work and a few more wait a short
// time. Everyone else is refused at once. Refusing is cheap; queueing work
// that nobody will wait for is not.
type limiter struct {
	slots chan struct{}
	queue chan struct{}
	wait  time.Duration
}

func newLimiter(inFlight, queued int, wait time.Duration) *limiter {
	return &limiter{
		slots: make(chan struct{}, inFlight),
		queue: make(chan struct{}, queued),
		wait:  wait,
	}
}

// acquire takes a slot. The caller must call release when the work is done.
// A nil limiter admits everyone.
func (l *limiter) acquire(ctx context.Context) (release func(), err error) {
	if l == nil {
		return func() {}, nil
	}
	release = func() { <-l.slots }
	select {
	case l.slots <- struct{}{}:
		return release, nil
	default:
	}
	select {
	case l.queue <- struct{}{}:
		defer func() { <-l.queue }()
	default:
		return nil, errOverloaded // the queue is full
	}
	timer := time.NewTimer(l.wait)
	defer timer.Stop()
	select {
	case l.slots <- struct{}{}:
		return release, nil
	case <-timer.C:
		return nil, errOverloaded
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
