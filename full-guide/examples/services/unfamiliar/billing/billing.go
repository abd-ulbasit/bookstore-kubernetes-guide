// Package billing charges invoices through a payment gateway. The network
// between the two fails now and then, so a charge is attempted more than once.
package billing

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"time"
)

// Request is one call to the gateway. The gateway applies a given
// IdempotencyKey once and answers a repeat with the first receipt.
type Request struct {
	IdempotencyKey string
	Invoice        string
	Cents          int64
}

// Gateway is the payment provider.
type Gateway interface {
	Charge(ctx context.Context, r Request) (receipt string, err error)
}

// ErrDeclined is final: asking again will not change the answer.
var ErrDeclined = errors.New("billing: card declined")

// Charger retries a charge that may not have reached the gateway.
type Charger struct {
	Gateway  Gateway
	Attempts int
	// Wait pauses between attempts; tests replace it so that nothing sleeps.
	Wait func(context.Context, time.Duration) error
}

// Charge collects cents for the invoice and returns the gateway's receipt.
func (c *Charger) Charge(ctx context.Context, invoice string, cents int64) (string, error) {
	if cents <= 0 {
		return "", fmt.Errorf("billing: invoice %s: amount %d", invoice, cents)
	}
	wait := c.Wait
	if wait == nil {
		wait = sleep
	}
	var last error
	backoff := 100 * time.Millisecond
	for attempt := 1; attempt <= c.Attempts; attempt++ {
		key, err := newKey()
		if err != nil {
			return "", err
		}
		receipt, err := c.Gateway.Charge(ctx, Request{IdempotencyKey: key, Invoice: invoice, Cents: cents})
		if err == nil {
			return receipt, nil
		}
		if errors.Is(err, ErrDeclined) {
			return "", err
		}
		last = err
		if attempt < c.Attempts {
			if err := wait(ctx, backoff); err != nil {
				return "", err
			}
			backoff *= 2
		}
	}
	return "", fmt.Errorf("billing: invoice %s: %d attempts: %w", invoice, c.Attempts, last)
}

func newKey() (string, error) {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("billing: idempotency key: %w", err)
	}
	return hex.EncodeToString(b), nil
}

func sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}
