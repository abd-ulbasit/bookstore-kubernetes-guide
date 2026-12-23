package plans

import (
	"context"
	"errors"
	"os"
	"slices"
	"testing"
	"time"
)

func TestSpread(t *testing.T) {
	got := Spread([]time.Duration{30, 10, 20})
	if got.Min != 10 || got.Median != 20 || got.Max != 30 {
		t.Fatalf("Spread = %+v", got)
	}
	if z := Spread(nil); z != (Timing{}) {
		t.Fatalf("Spread(nil) = %+v", z)
	}
}

func TestQuantile(t *testing.T) {
	d := []time.Duration{50, 10, 40, 20, 30}
	if got := Quantile(d, 0.99); got != 50 {
		t.Errorf("p99 = %d, want 50", got)
	}
	if got := Quantile(d, 0.5); got != 30 {
		t.Errorf("p50 = %d, want 30", got)
	}
	if !slices.Equal(d, []time.Duration{50, 10, 40, 20, 30}) {
		t.Error("Quantile reordered its input")
	}
	if got := Quantile(nil, 0.5); got != 0 {
		t.Errorf("empty = %d", got)
	}
}

// testRepo connects to the database in PLANS_TEST_DSN and gives the test a
// books table of its own, so a test never touches the lab's data.
func testRepo(t *testing.T, maxConns int32) *Repo {
	t.Helper()
	dsn := os.Getenv("PLANS_TEST_DSN")
	if dsn == "" {
		t.Skip("PLANS_TEST_DSN is not set: the lab runs these against PostgreSQL")
	}
	r, err := Open(t.Context(), dsn, maxConns)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Close)
	_, err = r.pool.Exec(t.Context(), `
		DROP TABLE IF EXISTS books;
		CREATE TABLE books (id text PRIMARY KEY, title text NOT NULL, author text NOT NULL, isbn text NOT NULL);
		INSERT INTO books SELECT 'b' || to_char(g, 'FM000'), 't', 'a', g::text FROM generate_series(1, 30) g`)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func ids(books []Book) []string {
	out := make([]string, len(books))
	for i, b := range books {
		out[i] = b.ID
	}
	return out
}

func TestKeysetReturnsTheSamePageAsOffset(t *testing.T) {
	r := testRepo(t, 2)
	ctx := t.Context()
	byOffset, err := r.ListOffset(ctx, 10, 10)
	if err != nil {
		t.Fatal(err)
	}
	byKey, err := r.ListAfter(ctx, "b010", 10)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(ids(byOffset), ids(byKey)) || len(byKey) != 10 {
		t.Fatalf("offset %v, keyset %v", ids(byOffset), ids(byKey))
	}
	first, err := r.ListAfter(ctx, "", 3)
	if err != nil || !slices.Equal(ids(first), []string{"b001", "b002", "b003"}) {
		t.Fatalf("first page %v, %v", ids(first), err)
	}
}

// A row deleted from page 1 between two requests shifts every later offset by
// one, so the reader never sees b011. The cursor does not move.
func TestDeleteBetweenPages(t *testing.T) {
	r := testRepo(t, 2)
	ctx := t.Context()
	if _, err := r.pool.Exec(ctx, `DELETE FROM books WHERE id = 'b005'`); err != nil {
		t.Fatal(err)
	}
	byOffset, err := r.ListOffset(ctx, 10, 10)
	if err != nil {
		t.Fatal(err)
	}
	byKey, err := r.ListAfter(ctx, "b010", 10)
	if err != nil {
		t.Fatal(err)
	}
	if byOffset[0].ID != "b012" || byKey[0].ID != "b011" {
		t.Fatalf("offset starts at %s, keyset at %s", byOffset[0].ID, byKey[0].ID)
	}
}

// With every connection busy, a fast query fails on its deadline without ever
// reaching the server, and the pool counts it as a cancelled acquire.
func TestBusyPoolFailsAFastQuery(t *testing.T) {
	r := testRepo(t, 1)
	conn, err := r.pool.Acquire(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Release()

	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	_, err = r.Get(ctx, "b001")
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("err = %v, want deadline exceeded", err)
	}
	if n := r.pool.Stat().CanceledAcquireCount(); n != 1 {
		t.Fatalf("cancelled acquires = %d, want 1", n)
	}
}

// The report pool is separate, so a full report pool leaves the lookups alone.
func TestLoadSeparatePoolKeepsLookupsAlive(t *testing.T) {
	lookups := testRepo(t, 2)
	reports := testRepo(t, 1)
	cfg := Load{Duration: time.Second, Every: 20 * time.Millisecond, Deadline: 200 * time.Millisecond,
		Reports: 2, ReportSeconds: 0.3, BookID: "b001"}
	got := cfg.Run(t.Context(), lookups, reports)
	if got.Failed != 0 || got.OK == 0 {
		t.Fatalf("separate pools: %+v", got)
	}
	shared := cfg.Run(t.Context(), reports, reports)
	if shared.Failed == 0 || shared.MostAcquiredSeen != 1 {
		t.Fatalf("shared pool of 1: want failed lookups and the one connection seen in use: %+v", shared)
	}
}
