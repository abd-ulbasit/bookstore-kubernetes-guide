package consumer

import (
	"context"
	"math/rand/v2"
	"time"
)

// Policy bounds the work spent on one message.
type Policy struct {
	Attempts  int           // 0 means for ever: the broken setting
	Base, Cap time.Duration // backoff: doubles from Base, never above Cap
	Timeout   time.Duration // deadline of one attempt
	RetryDown bool          // the broken setting: count an outage against the message
}

// Do calls fn until it succeeds, the failure is not temporary, the attempts
// are used up or ctx ends. It returns the attempts made.
func (p Policy) Do(ctx context.Context, fn func(context.Context) error) (int, error) {
	wait := p.Base
	for n := 1; ; n++ {
		attempt, cancel := context.WithTimeout(ctx, p.Timeout)
		err := fn(attempt)
		cancel()
		if err == nil || ctx.Err() != nil || n == p.Attempts {
			return n, err
		}
		// Attempts 0 is the broken consumer: it retries anything, for ever.
		if kind, _ := Classify(err); p.Attempts != 0 && (kind == Bad || kind == Down && !p.RetryDown) {
			return n, err
		}
		// Between half and all of wait, so that workers do not retry together.
		select {
		case <-time.After(wait/2 + rand.N(wait/2+1)):
		case <-ctx.Done():
			return n, err
		}
		wait = min(2*wait, p.Cap)
	}
}
