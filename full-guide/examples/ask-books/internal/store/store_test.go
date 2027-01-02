package store

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"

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

// Two indexers on one document: the advisory lock in Replace makes the second
// wait. Without it both insert the same rows and one fails. This writes, so
// ASKBOOKS_TEST_OWNER_DSN is the URL of the role that owns the tables.
func TestTwoIndexersCanReplaceOneDocument(t *testing.T) {
	url := os.Getenv("ASKBOOKS_TEST_OWNER_DSN")
	if url == "" {
		t.Skip("ASKBOOKS_TEST_OWNER_DSN is not set")
	}
	ctx := context.Background()
	db, err := Open(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Pool.Close)
	index := Index{Name: "test-lock", Words: 10, Model: "test"}
	if err := db.AddIndex(ctx, index); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		// Passages and built rows go with the index.
		if _, err := db.Pool.Exec(ctx, `DELETE FROM indexes WHERE name = $1`, index.Name); err != nil {
			t.Error(err)
		}
	})
	texts, vectors := make([]string, 200), make([][]float32, 200)
	for i := range texts {
		texts[i], vectors[i] = "text", make([]float32, 384)
		vectors[i][0] = 1
	}
	w := Work{Index: index, Tenant: "test", Doc: "doc", UpdatedAt: time.Now()}
	for range 20 {
		failed := make(chan error, 2)
		for range 2 {
			go func() { failed <- db.Replace(ctx, w, "test", texts, vectors) }()
		}
		for range 2 {
			if err := <-failed; err != nil {
				t.Error(err)
			}
		}
		if t.Failed() {
			return
		}
	}
}
