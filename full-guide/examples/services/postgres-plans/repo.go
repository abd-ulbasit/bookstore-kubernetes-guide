// Package plans holds the two catalog queries the lab measures and the load
// that shows what one slow statement does to a small pool.
package plans

import (
	"context"
	"fmt"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Book is one row of the catalog's books table.
type Book struct{ ID, Title, Author, ISBN string }

// The first statement is the one in the catalog service
// (bookstore-platform/app/catalog/repository.go). The second asks for the rows
// after a key: the primary key index goes straight there, however deep it is.
// An empty string sorts before every id, so it asks for the first page.
const (
	offsetSQL = `SELECT id, title, author, isbn FROM books ORDER BY id LIMIT $1 OFFSET $2`
	afterSQL  = `SELECT id, title, author, isbn FROM books WHERE id > $1 ORDER BY id LIMIT $2`
	getSQL    = `SELECT id, title, author, isbn FROM books WHERE id = $1`
)

// Repo reads the catalog through a connection pool.
type Repo struct{ pool *pgxpool.Pool }

// Open makes a pool of at most maxConns connections. The catalog service uses
// 8. pgx's own default is the larger of 4 and the CPU count.
func Open(ctx context.Context, dsn string, maxConns int32) (*Repo, error) {
	cfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, fmt.Errorf("parse dsn: %w", err)
	}
	cfg.MaxConns = maxConns
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, fmt.Errorf("connect: %w", err)
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, fmt.Errorf("ping: %w", err)
	}
	return &Repo{pool: pool}, nil
}

// Close releases the pool.
func (r *Repo) Close() { r.pool.Close() }

// ListOffset is the catalog's page: the server produces and throws away the
// first offset rows before it returns any.
func (r *Repo) ListOffset(ctx context.Context, limit, offset int) ([]Book, error) {
	return r.query(ctx, offsetSQL, limit, offset)
}

// ListAfter returns the page that follows the id in after. The caller keeps the
// last id of a page as the cursor for the next one.
func (r *Repo) ListAfter(ctx context.Context, after string, limit int) ([]Book, error) {
	return r.query(ctx, afterSQL, after, limit)
}

// Get reads one book by primary key.
func (r *Repo) Get(ctx context.Context, id string) (Book, error) {
	books, err := r.query(ctx, getSQL, id)
	if err != nil {
		return Book{}, err
	}
	if len(books) == 0 {
		return Book{}, pgx.ErrNoRows
	}
	return books[0], nil
}

func (r *Repo) query(ctx context.Context, sql string, args ...any) ([]Book, error) {
	rows, err := r.pool.Query(ctx, sql, args...)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[Book])
}
