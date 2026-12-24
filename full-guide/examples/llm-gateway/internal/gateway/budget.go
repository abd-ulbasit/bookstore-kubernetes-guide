package gateway

import (
	"sync"
	"time"
)

// budget is a fixed window of tokens per tenant. It lives in this process, so
// two replicas allow twice the number. A limit that must hold across replicas
// needs a shared store that reserves atomically.
type budget struct {
	mu     sync.Mutex
	limit  int
	window time.Duration
	start  time.Time
	used   map[string]int
	broken bool // check, call, then charge
}

func newBudget(c Config) *budget {
	return &budget{limit: c.Budget, window: c.BudgetWindow, used: map[string]int{}, broken: c.broken(CheckThenBill)}
}

// reserve takes the estimate out of the budget before the model is called. It
// returns settle, which replaces the estimate with what the request cost, or
// the time until the window resets.
func (b *budget) reserve(tenant string, estimate int) (settle func(actual int), retryAfter time.Duration) {
	b.mu.Lock()
	defer b.mu.Unlock()
	now := time.Now()
	if now.Sub(b.start) >= b.window {
		b.start = now.Truncate(b.window)
		clear(b.used)
	}
	held := estimate
	if b.broken {
		// Looks right with one request at a time. With twenty at once, all of
		// them read the same "used" before any of them has added to it.
		held = 0
		if b.used[tenant] >= b.limit {
			return nil, b.start.Add(b.window).Sub(now)
		}
	} else if b.used[tenant]+estimate > b.limit {
		return nil, b.start.Add(b.window).Sub(now)
	}
	b.used[tenant] += held
	window := b.start
	return func(actual int) {
		b.mu.Lock()
		defer b.mu.Unlock()
		if b.start.Equal(window) {
			b.used[tenant] += actual - held
		} else {
			// The window turned over while the answer streamed. Charge the
			// new one rather than lose the tokens.
			b.used[tenant] += actual
		}
	}, 0
}
