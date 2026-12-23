package main

import (
	"strings"
	"testing"
	"time"
)

func TestDecodeOrder(t *testing.T) {
	tests := []struct {
		name, body string
		ok         bool
	}{
		{"valid", `{"book_id":1,"qty":2}`, true},
		{"trailing newline", "{\"book_id\":1,\"qty\":2}\n", true},
		{"no qty", `{"book_id":1}`, false},
		{"negative", `{"book_id":-1,"qty":2}`, false},
		{"too many", `{"book_id":1,"qty":101}`, false},
		{"unknown field", `{"book_id":1,"qty":1,"price":0}`, false},
		{"two objects", `{"book_id":1,"qty":1}{"book_id":2,"qty":1}`, false},
		{"not JSON", `book_id=1`, false},
		{"empty", ``, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := decodeOrder(strings.NewReader(tt.body))
			if (err == nil) != tt.ok {
				t.Fatalf("decodeOrder(%q) error = %v, want ok = %v", tt.body, err, tt.ok)
			}
		})
	}
}

// Whatever arrives, the decoder must not panic, and what it accepts must be
// inside the limits.
func FuzzDecodeOrder(f *testing.F) {
	f.Add(`{"book_id":1,"qty":2}`)
	f.Add(`{"book_id":1e9,"qty":"2"}`)
	f.Add(`[[[[`)
	f.Fuzz(func(t *testing.T, body string) {
		o, err := decodeOrder(strings.NewReader(body))
		if err == nil && (o.BookID < 1 || o.Qty < 1 || o.Qty > 100) {
			t.Fatalf("accepted %+v from %q", o, body)
		}
	})
}

func TestConfig(t *testing.T) {
	env := map[string]string{"BROKEN": "no-deadline,no-coalesce", "POOL_SIZE": "4"}
	c, err := loadConfig(func(k string) string { return env[k] })
	if err != nil || c.QueryTimeout != 0 || c.PoolSize != 4 || !c.isBroken("no-coalesce") {
		t.Fatalf("config = %+v, error = %v", c, err)
	}
	for k, v := range map[string]string{"BROKEN": "typo", "POOL_SIZE": "0", "DRAIN_DELAY": "5"} {
		_, err := loadConfig(func(name string) string {
			if name == k {
				return v
			}
			return ""
		})
		if err == nil {
			t.Errorf("%s=%s was accepted", k, v)
		}
	}
}

// The budget is only real if the parts fit. A change to one limit that breaks
// the sum fails here.
func TestBudget(t *testing.T) {
	c := defaultConfig()
	if sum := c.QueueWait + c.AcquireTimeout + c.QueryTimeout + c.BodyTimeout; sum > c.RequestTimeout {
		t.Errorf("steps the caller waits for add up to %s, over %s", sum, c.RequestTimeout)
	}
	// The longest handler: the request budget, then the detached publish, then
	// the detached status write with its own wait for a connection.
	longest := c.RequestTimeout + c.PublishTimeout + c.SettleTimeout
	if longest > c.ShutdownTimeout {
		t.Errorf("a handler can run %s, shutdown waits %s", longest, c.ShutdownTimeout)
	}
	// Kubernetes kills the process after terminationGracePeriodSeconds, 30 by
	// default. Leave 5s for joining, flushing and closing.
	if total := c.DrainDelay + c.ShutdownTimeout + 5*time.Second; total >= 30*time.Second {
		t.Errorf("shutdown can take %s", total)
	}
}
