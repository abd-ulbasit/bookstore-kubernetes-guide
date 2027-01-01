package eval

import (
	"context"
	"fmt"
	"io"
	"slices"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/store"
)

// ANN compares the approximate (HNSW) search with the exact one for every
// question: how many of the exact five it returns, how many rows come back at
// all, and how long each takes. The planner is forced both ways, so that each
// row of the table measures the search it names, whatever the planner would
// pick.
func ANN(ctx context.Context, w io.Writer, db store.DB, s ask.Service, index store.Index, qs []Question) error {
	exact := []string{"SET LOCAL enable_indexscan = off"}
	hnsw := func(more ...string) []string {
		return append([]string{"SET LOCAL enable_seqscan = off", "SET LOCAL enable_bitmapscan = off", "SET LOCAL enable_sort = off"}, more...)
	}
	runs := []struct {
		name     string
		settings []string
	}{
		{"exact", exact},
		{"hnsw, iterative off", hnsw("SET LOCAL hnsw.iterative_scan = off")},
		{"hnsw, strict_order", hnsw("SET LOCAL hnsw.iterative_scan = strict_order")},
	}
	type tally struct {
		same, rows, wanted int
		times              []time.Duration
	}
	model := s.Embedders[index.Model]
	sum := map[string]*tally{}
	for _, q := range qs {
		v, err := model.Embed(ctx, []string{q.Text})
		if err != nil {
			return err
		}
		tenant := Tenant(q.Book)
		var want []int64
		for _, run := range runs {
			var ids []int64
			var took time.Duration
			err := db.AsTenant(ctx, tenant, func(tx pgx.Tx) error {
				for _, set := range run.settings {
					if _, err := tx.Exec(ctx, set); err != nil {
						return err
					}
				}
				start := time.Now()
				rows, err := tx.Query(ctx, `SELECT id FROM passages WHERE index_name = $2 AND tenant = $3
					ORDER BY embedding <=> $1::vector LIMIT 5`, store.Vector(v[0]), index.Name, tenant)
				if err != nil {
					return err
				}
				ids, err = pgx.CollectRows(rows, pgx.RowTo[int64])
				took = time.Since(start)
				return err
			})
			if err != nil {
				return err
			}
			if run.name == "exact" {
				want = ids
			}
			key := run.name + "|" + tenant
			t := sum[key]
			if t == nil {
				t = &tally{}
				sum[key] = t
			}
			for _, id := range ids {
				if slices.Contains(want, id) {
					t.same++
				}
			}
			t.rows += len(ids)
			t.wanted += len(want)
			t.times = append(t.times, took)
		}
	}
	keys := make([]string, 0, len(sum))
	for k := range sum {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	fmt.Fprintf(w, "%-22s %-6s %9s %12s %10s\n", "search", "tenant", "recall@5", "rows of 5", "median ms")
	for _, k := range keys {
		t := sum[k]
		slices.Sort(t.times)
		name, tenant, _ := strings.Cut(k, "|")
		fmt.Fprintf(w, "%-22s %-6s %9.3f %12.2f %10.2f\n", name, tenant, float64(t.same)/float64(t.wanted),
			float64(t.rows)/float64(len(t.times)), float64(t.times[len(t.times)/2].Microseconds())/1000)
	}
	return nil
}
