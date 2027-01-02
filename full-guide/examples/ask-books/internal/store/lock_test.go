package store

import (
	"context"
	"os"
	"testing"
	"time"
)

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
