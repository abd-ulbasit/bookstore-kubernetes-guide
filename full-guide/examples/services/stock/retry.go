package main

import (
	"context"
	"errors"
	"math/rand/v2"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
)

// errVersion says a version column moved between the read and the write.
var errVersion = errors.New("the row changed since it was read")

// retryable says PostgreSQL gave up on this transaction and a new one may
// succeed: a serialization failure or a deadlock. Nothing of it was committed.
func retryable(err error) bool {
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		return pg.Code == "40001" || pg.Code == "40P01"
	}
	return errors.Is(err, errVersion)
}

// retry runs a WHOLE transaction again, not its last statement: what the earlier
// statements read is out of date. So fn may run several times, and must do
// nothing that a rollback cannot undo (no email, no message, no HTTP call).
func retry(ctx context.Context, attempts int, onRetry func(error), fn func() error) error {
	wait := 2 * time.Millisecond
	for i := 1; ; i++ {
		err := fn()
		if err == nil || !retryable(err) || i >= attempts {
			return err
		}
		onRetry(err)
		// Jitter: two transactions that collided must not return together.
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(rand.N(wait)):
		}
		wait = min(2*wait, 100*time.Millisecond)
	}
}
