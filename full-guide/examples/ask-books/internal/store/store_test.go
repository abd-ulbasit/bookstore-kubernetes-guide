package store

import (
	"context"
	"os"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"
)

// These tests need a database that holds passages of at least two tenants:
// ASKBOOKS_TEST_DSN is the URL of the ask_reader role.
func testDB(t *testing.T) DB {
	url := os.Getenv("ASKBOOKS_TEST_DSN")
	if url == "" {
		t.Skip("ASKBOOKS_TEST_DSN is not set")
	}
	db, err := Open(context.Background(), url)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Pool.Close)
	return db
}

func tenants(t *testing.T, tx pgx.Tx) []string {
	// Deliberately without "WHERE tenant": the query someone writes one day.
	rows, err := tx.Query(context.Background(), `SELECT DISTINCT tenant FROM passages ORDER BY 1`)
	if err != nil {
		t.Fatal(err)
	}
	got, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		t.Fatal(err)
	}
	return got
}

func TestAForgottenFilterStillShowsOneTenant(t *testing.T) {
	db := testDB(t)
	err := db.AsTenant(context.Background(), "south", func(tx pgx.Tx) error {
		if got := tenants(t, tx); len(got) != 1 || got[0] != "south" {
			t.Errorf("as tenant south the query shows %v", got)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

// The path taken when the embedding model is down, and so rarely run.
func TestWordsAloneFindPassages(t *testing.T) {
	db := testDB(t)
	index, err := db.Active(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	found, err := db.Search(context.Background(), "south", index.Name, nil, "Who was milking the china cow?", false, 5)
	if err != nil || len(found) == 0 {
		t.Fatalf("%d passages, %v", len(found), err)
	}
}

func TestNoTenantShowsNothing(t *testing.T) {
	db := testDB(t)
	err := pgx.BeginFunc(context.Background(), db.Pool, func(tx pgx.Tx) error {
		if got := tenants(t, tx); len(got) != 0 {
			t.Errorf("with no tenant the query shows %v", got)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

// One connection, so that the second transaction meets what the first left.
func TestTheTenantEndsWithTheTransaction(t *testing.T) {
	testDB(t) // skips without a database
	url, sep := os.Getenv("ASKBOOKS_TEST_DSN"), "?"
	if strings.Contains(url, "?") {
		sep = "&"
	}
	db, err := Open(context.Background(), url+sep+"pool_max_conns=1")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Pool.Close)
	if err := db.AsTenant(context.Background(), "south", func(pgx.Tx) error { return nil }); err != nil {
		t.Fatal(err)
	}
	err = pgx.BeginFunc(context.Background(), db.Pool, func(tx pgx.Tx) error {
		if got := tenants(t, tx); len(got) != 0 {
			t.Errorf("after tenant south the next transaction shows %v", got)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}
