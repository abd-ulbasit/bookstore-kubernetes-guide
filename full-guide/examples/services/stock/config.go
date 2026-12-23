package main

import (
	"fmt"
	"slices"
	"strings"
	"time"
)

type config struct {
	Addr     string
	DSN      string
	Strategy string // how stock is taken: atomic, forupdate, version, serializable
	PoolSize int
	// The budget of one request and of one statement (chapter 20.01).
	RequestTimeout   time.Duration
	StatementTimeout time.Duration
	Retries          int // attempts for one transaction
	CacheTTL         time.Duration
	Crash            string // lab only: "before-commit" or "after-commit"

	broken []string
}

// The faults BREAK can switch on, each one the absence of one repair. Never set
// it outside a lab.
var faults = []string{
	"no-key",           // the Idempotency-Key is ignored
	"key-outside-tx",   // the key is read and written in other transactions
	"read-then-write",  // stock is read, computed in Go and written back
	"lock-order",       // books are locked in the order the caller sent them
	"notify-in-tx",     // a side effect inside the function that is retried
	"no-tenant-filter", // the list query forgets WHERE tenant
	"session-tenant",   // app.tenant is set for the session, not the transaction
	"stale-cache",      // the cache stores whatever it loaded
	"extra-field",      // the list answer gains a field
}

var strategies = []string{"atomic", "forupdate", "version", "serializable"}

func (c config) isBroken(fault string) bool { return slices.Contains(c.broken, fault) }

func defaultConfig() config {
	return config{
		Addr: ":8080", Strategy: "atomic", PoolSize: 16,
		RequestTimeout: 5 * time.Second, StatementTimeout: 3 * time.Second,
		Retries: 8, CacheTTL: 30 * time.Second,
	}
}

// loadConfig reads the environment. An unknown value stops the start: a
// misspelt fault or strategy must not run as if it had been applied.
func loadConfig(getenv func(string) string) (config, error) {
	c := defaultConfig()
	if v := getenv("ADDR"); v != "" {
		c.Addr = v
	}
	c.DSN = getenv("DB_DSN")
	if v := getenv("STRATEGY"); v != "" {
		if !slices.Contains(strategies, v) {
			return c, fmt.Errorf("unknown STRATEGY %q", v)
		}
		c.Strategy = v
	}
	c.Crash = getenv("CRASH")
	if c.Crash != "" && c.Crash != "before-commit" && c.Crash != "after-commit" {
		return c, fmt.Errorf("unknown CRASH %q", c.Crash)
	}
	for f := range strings.SplitSeq(getenv("BREAK"), ",") {
		if f == "" {
			continue
		}
		if !slices.Contains(faults, f) {
			return c, fmt.Errorf("unknown fault in BREAK: %q", f)
		}
		c.broken = append(c.broken, f)
	}
	return c, nil
}
