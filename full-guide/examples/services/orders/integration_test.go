package main

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"
)

// testStore needs a real PostgreSQL with schema.sql applied, named by
// TEST_DATABASE_URL. A fake would not cancel a statement the way the server
// does. Chapter 15.02 shows Testcontainers, which starts one per test run.
func testStore(t *testing.T, change func(*config)) *pgStore {
	t.Helper()
	cfg := defaultConfig()
	cfg.DSN = os.Getenv("TEST_DATABASE_URL")
	if cfg.DSN == "" {
		t.Skip("TEST_DATABASE_URL is not set")
	}
	change(&cfg)
	db, err := newPGStore(t.Context(), cfg)
	if err != nil {
		t.Fatal(errClass(err))
	}
	t.Cleanup(db.Close)
	return db
}

func TestStoreRoundTrip(t *testing.T) {
	db := testStore(t, func(*config) {})
	id, err := db.InsertOrder(t.Context(), orderRequest{BookID: 1, Qty: 2})
	if err != nil {
		t.Fatal(err)
	}
	if err := db.SetStatus(t.Context(), id, "published"); err != nil {
		t.Fatal(err)
	}
	var status string
	err = db.pool.QueryRow(t.Context(), "SELECT status FROM orders WHERE id=$1", id).Scan(&status)
	if err != nil || status != "published" {
		t.Fatalf("status = %q, %v", status, err)
	}
	if _, err := db.Book(t.Context(), 100000); !errors.Is(err, errNotFound) {
		t.Fatalf("missing book: %v", err)
	}
}

func TestStoreQueryDeadline(t *testing.T) {
	db := testStore(t, func(c *config) { c.DBWork, c.QueryTimeout = 5*time.Second, 100*time.Millisecond })
	start := time.Now()
	_, err := db.InsertOrder(t.Context(), orderRequest{BookID: 1, Qty: 1})
	if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) > 2*time.Second {
		t.Fatalf("after %s: %v", time.Since(start), err)
	}
}

func TestStorePoolWaitIsBounded(t *testing.T) {
	db := testStore(t, func(c *config) { c.PoolSize, c.AcquireTimeout = 1, 100*time.Millisecond })
	held, err := db.pool.Acquire(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer held.Release()
	if _, err := db.Book(t.Context(), 1); !errors.Is(err, errPoolBusy) {
		t.Fatalf("with every connection taken: %v", err)
	}
}
