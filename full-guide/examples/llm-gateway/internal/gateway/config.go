// Package gateway is an LLM gateway small enough to read in one sitting. It
// authenticates a tenant, limits and orders the requests, passes the model's
// token stream through, and writes down what each request cost.
package gateway

import (
	"slices"
	"strings"
	"time"
)

// Config holds every limit. Nothing here has an "unlimited" value on purpose:
// a limit you have not chosen is a limit the next overload chooses for you.
type Config struct {
	Models []string // model names a client may ask for; also the metric labels

	Slots      int           // requests sent to the model servers at once
	QueueLen   int           // waiting requests per tenant; above it, 429
	MaxWaiting int           // waiting requests in total; above it, 503
	QueueWait  time.Duration // longest wait for a slot; after it, 503

	TTFT  time.Duration // first clock: request sent to first piece
	Idle  time.Duration // second clock: one piece to the next
	Total time.Duration // third clock: the whole answer

	WriteTimeout time.Duration // one write to the client

	MaxBody      int64
	MaxTokens    int // cap, and the default when the client names none
	Budget       int // tokens per tenant per window, in this process
	BudgetWindow time.Duration

	// Broken names the fixes to leave out, comma separated, so that the lab can
	// measure what each one prevents. Production code would not have this.
	Broken string
}

// The names Broken accepts.
const (
	HideFlush     = "hide-flush"
	Detached      = "detached-context"
	OneClock      = "one-clock"
	NoWriteLimit  = "no-write-deadline"
	FIFO          = "fifo"
	CheckThenBill = "check-then-charge"
)

func (c Config) broken(name string) bool {
	return slices.Contains(strings.Split(c.Broken, ","), name)
}

// Defaults are the values the lab starts from.
func Defaults() Config {
	return Config{
		Models: []string{"bookstore-sim"},
		Slots:  4, QueueLen: 32, MaxWaiting: 64, QueueWait: 60 * time.Second,
		TTFT: 10 * time.Second, Idle: 5 * time.Second, Total: 5 * time.Minute,
		WriteTimeout: 5 * time.Second,
		MaxBody:      64 << 10, MaxTokens: 4096,
		Budget: 1_000_000, BudgetWindow: time.Minute,
	}
}
