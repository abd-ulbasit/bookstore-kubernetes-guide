// Package store keeps documents and passages in PostgreSQL with pgvector.
package store

import (
	"context"
	_ "embed"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

//go:embed schema.sql
var schema string

// DB is the pool of one role.
type DB struct{ Pool *pgxpool.Pool }

// Index is one way of cutting and embedding the documents.
type Index struct {
	Name  string
	Words int
	Model string
}

// Passage is one search result. Text stays out of logs and traces; ID, Doc and
// Ord are what those carry.
type Passage struct {
	ID    int64   `json:"id"`
	Doc   string  `json:"doc"`
	Ord   int     `json:"ord"`
	Text  string  `json:"text"`
	Score float64 `json:"score"`
}

// Open connects. The URL names the role; the password comes from PGPASSWORD.
func Open(ctx context.Context, url string) (DB, error) {
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		return DB{}, err
	}
	return DB{pool}, pool.Ping(ctx)
}

// Init creates the tables and the policy. It needs the owner.
func (db DB) Init(ctx context.Context) error {
	_, err := db.Pool.Exec(ctx, schema)
	return err
}

// AddIndex registers an index. The sync loop fills it; nothing reads it until
// it is activated.
// Asking again for the same index does nothing. The same name with another
// size or model is an error, not a silent no.
func (db DB) AddIndex(ctx context.Context, i Index) error {
	tag, err := db.Pool.Exec(ctx, `INSERT INTO indexes (name, words, model) VALUES ($1, $2, $3)
		ON CONFLICT (name) DO NOTHING`, i.Name, i.Words, i.Model)
	if err != nil || tag.RowsAffected() == 1 {
		return err
	}
	have, err := db.ByName(ctx, i.Name)
	if err == nil && have != i {
		err = fmt.Errorf("index %s exists with %d words and model %s", i.Name, have.Words, have.Model)
	}
	return err
}

// Activate switches the service to another index in one transaction. It
// refuses an index that is behind, so that a switch cannot lose documents.
func (db DB) Activate(ctx context.Context, name string) error {
	return pgx.BeginFunc(ctx, db.Pool, func(tx pgx.Tx) error {
		var behind int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM (`+pendingSQL+`) p WHERE name = $1`, name).Scan(&behind); err != nil {
			return err
		}
		if behind > 0 {
			return fmt.Errorf("index %s is behind on %d documents", name, behind)
		}
		if _, err := tx.Exec(ctx, `UPDATE indexes SET active = false WHERE active`); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `UPDATE indexes SET active = true WHERE name = $1`, name)
		if err == nil && tag.RowsAffected() != 1 {
			return fmt.Errorf("no index %s", name)
		}
		return err
	})
}

// Active returns the index the service answers from.
func (db DB) Active(ctx context.Context) (Index, error) {
	var i Index
	err := db.Pool.QueryRow(ctx, `SELECT name, words, model FROM indexes WHERE active`).Scan(&i.Name, &i.Words, &i.Model)
	return i, err
}

// ByName returns one index, active or not.
func (db DB) ByName(ctx context.Context, name string) (Index, error) {
	var i Index
	err := db.Pool.QueryRow(ctx, `SELECT name, words, model FROM indexes WHERE name = $1`, name).Scan(&i.Name, &i.Words, &i.Model)
	return i, err
}

// Put stores a new version of a document. Delete marks one as gone. Neither
// touches a passage: the sync loop does, and the time between is the lag.
func (db DB) Put(ctx context.Context, tenant, doc, body string) error {
	_, err := db.Pool.Exec(ctx, `INSERT INTO sources (tenant, doc, body) VALUES ($1, $2, $3)
		ON CONFLICT (tenant, doc) DO UPDATE SET body = excluded.body, deleted = false, updated_at = clock_timestamp()`,
		tenant, doc, body)
	return err
}

// Delete marks a document as deleted.
func (db DB) Delete(ctx context.Context, tenant, doc string) error {
	tag, err := db.Pool.Exec(ctx, `UPDATE sources SET deleted = true, body = '', updated_at = clock_timestamp()
		WHERE tenant = $1 AND doc = $2`, tenant, doc)
	if err == nil && tag.RowsAffected() != 1 {
		return fmt.Errorf("no document %s of tenant %s", doc, tenant)
	}
	return err
}

// pendingSQL lists every index and document that disagree.
const pendingSQL = `SELECT i.name, i.words, i.model, s.tenant, s.doc, s.body, s.deleted, s.updated_at
	FROM indexes i CROSS JOIN sources s
	LEFT JOIN built b ON (b.index_name, b.tenant, b.doc) = (i.name, s.tenant, s.doc)
	WHERE b.source_at IS DISTINCT FROM s.updated_at`

// Work is one document that an index has not caught up with.
type Work struct {
	Index
	Tenant, Doc, Body string
	Deleted           bool
	UpdatedAt         time.Time
}

// Pending returns the work there is: deletions first, because they need no
// model, and then the oldest.
func (db DB) Pending(ctx context.Context) ([]Work, error) {
	rows, err := db.Pool.Query(ctx, pendingSQL+` ORDER BY s.deleted DESC, s.updated_at`)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (Work, error) {
		var w Work
		return w, r.Scan(&w.Name, &w.Words, &w.Model, &w.Tenant, &w.Doc, &w.Body, &w.Deleted, &w.UpdatedAt)
	})
}

// IndexLag is how far one index is behind the documents.
type IndexLag struct {
	Index   string
	Active  bool
	Pending int
	Seconds float64 // how long the oldest waiting document has waited
}

// Lag reports every index on its own. A new index is behind by every document,
// and its age says nothing about what the service answers from.
func (db DB) Lag(ctx context.Context) ([]IndexLag, error) {
	rows, err := db.Pool.Query(ctx, `SELECT i.name, i.active, count(p.name),
			coalesce(extract(epoch FROM clock_timestamp() - min(p.updated_at)), 0)::float8
		FROM indexes i LEFT JOIN (`+pendingSQL+`) p ON p.name = i.name
		GROUP BY i.name, i.active ORDER BY i.name`)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[IndexLag])
}

// Replace swaps the passages of one document in one index, in one transaction:
// a search sees the old version or the new one, never half of each. The lock
// makes a second indexer wait for the first: without it both delete the old
// rows and both insert new ones.
func (db DB) Replace(ctx context.Context, w Work, splitter string, texts []string, vectors [][]float32) error {
	return pgx.BeginFunc(ctx, db.Pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`,
			w.Name+"/"+w.Tenant+"/"+w.Doc); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM passages WHERE index_name = $1 AND tenant = $2 AND doc = $3`,
			w.Name, w.Tenant, w.Doc); err != nil {
			return err
		}
		batch := &pgx.Batch{}
		for n, text := range texts {
			batch.Queue(`INSERT INTO passages (index_name, tenant, doc, ord, splitter, model, body, embedding)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $8::vector)`,
				w.Name, w.Tenant, w.Doc, n, splitter, w.Model, text, Vector(vectors[n]))
		}
		batch.Queue(`INSERT INTO built (index_name, tenant, doc, source_at) VALUES ($1, $2, $3, $4)
			ON CONFLICT (index_name, tenant, doc) DO UPDATE SET source_at = excluded.source_at`,
			w.Name, w.Tenant, w.Doc, w.UpdatedAt)
		return tx.SendBatch(ctx, batch).Close()
	})
}

// Vector writes a vector in pgvector's text form.
func Vector(v []float32) string {
	s := make([]string, len(v))
	for i, x := range v {
		s[i] = strconv.FormatFloat(float64(x), 'g', -1, 32)
	}
	return "[" + strings.Join(s, ",") + "]"
}

// Both queries name the tenant although row-level security would do it: two
// locks, and the planner can use the condition.
const vectorSQL = `SELECT id, doc, ord, body, 1 - (embedding <=> $1::vector) FROM passages
	WHERE index_name = $2 AND tenant = $3
	ORDER BY embedding <=> $1::vector LIMIT $4`

// Reciprocal rank fusion: each list gives a passage 1/(60+rank), and the sums
// are ordered. Only ranks are used, because a cosine similarity and a text
// rank have no common scale. plainto_tsquery joins the words with "and", which
// no whole question satisfies, so it is turned into "or".
const hybridSQL = `WITH meaning AS (
	SELECT id, row_number() OVER () AS r FROM (
		SELECT id FROM passages WHERE index_name = $2 AND tenant = $3
		ORDER BY embedding <=> $1::vector LIMIT 20) m
), q AS (
	SELECT replace(plainto_tsquery('english', $5)::text, '&', '|')::tsquery AS query
), keyword AS (
	SELECT id, row_number() OVER () AS r FROM (
		SELECT id FROM passages, q WHERE index_name = $2 AND tenant = $3 AND words @@ query
		ORDER BY ts_rank_cd(words, query, 1) DESC, id LIMIT 20) k
), fused AS (
	SELECT id, sum(1.0 / (60 + r)) AS score
	FROM (SELECT * FROM meaning UNION ALL SELECT * FROM keyword) both_lists GROUP BY id
)
SELECT id, doc, ord, body, score FROM fused JOIN passages USING (id)
ORDER BY score DESC, id LIMIT $4`

// Search returns the k best passages of one tenant. With a nil vector it uses
// the words alone, which is what is left when the embedding model is down.
func (db DB) Search(ctx context.Context, tenant, index string, vector []float32, query string, hybrid bool, k int) ([]Passage, error) {
	var found []Passage
	err := db.AsTenant(ctx, tenant, func(tx pgx.Tx) error {
		var rows pgx.Rows
		var err error
		switch {
		case vector == nil:
			rows, err = tx.Query(ctx, `SELECT id, doc, ord, body, ts_rank_cd(words, query, 1)
				FROM passages, (SELECT replace(plainto_tsquery('english', $1)::text, '&', '|')::tsquery AS query) q
				WHERE index_name = $2 AND tenant = $3 AND words @@ query ORDER BY 5 DESC, id LIMIT $4`, query, index, tenant, k)
		case hybrid:
			rows, err = tx.Query(ctx, hybridSQL, Vector(vector), index, tenant, k, query)
		default:
			rows, err = tx.Query(ctx, vectorSQL, Vector(vector), index, tenant, k)
		}
		if err != nil {
			return err
		}
		found, err = pgx.CollectRows(rows, pgx.RowToStructByPos[Passage])
		return err
	})
	return found, err
}

// AsTenant runs fn in a transaction that can see one tenant's rows. The third
// argument of set_config ends the setting with the transaction, so a pooled
// connection cannot carry it to the next request.
func (db DB) AsTenant(ctx context.Context, tenant string, fn func(pgx.Tx) error) error {
	return pgx.BeginFunc(ctx, db.Pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT set_config('app.tenant', $1, true)`, tenant); err != nil {
			return err
		}
		return fn(tx)
	})
}
