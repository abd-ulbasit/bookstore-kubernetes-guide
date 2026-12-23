package main

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"
)

var (
	errPoolBusy = errors.New("no database connection became free")
	errNotFound = errors.New("not found")
)

var tracer = otel.Tracer("github.com/bookstore/services/orders")

type pgStore struct {
	pool    *pgxpool.Pool
	acquire time.Duration // 0 = wait as long as the caller does
	query   time.Duration
	work    time.Duration
}

func newPGStore(ctx context.Context, cfg config) (*pgStore, error) {
	pc, err := pgxpool.ParseConfig(cfg.DSN)
	if err != nil {
		return nil, err
	}
	pc.MaxConns = int32(cfg.PoolSize)
	pool, err := pgxpool.NewWithConfig(ctx, pc)
	if err != nil {
		return nil, err
	}
	return &pgStore{pool: pool, acquire: cfg.AcquireTimeout, query: cfg.QueryTimeout, work: cfg.DBWork}, nil
}

func (s *pgStore) Close() { s.pool.Close() }

// Ping bypasses the two limits below; the caller bounds it.
func (s *pgStore) Ping(ctx context.Context) error { return s.pool.Ping(ctx) }

// do runs one statement: a bounded wait for a connection, then a bounded
// statement, both inside a span. The two waits fail with different errors, so
// "the pool is full" and "the database is slow" stay apart in the logs.
func (s *pgStore) do(ctx context.Context, name string, fn func(context.Context, *pgxpool.Conn) error) (err error) {
	ctx, span := tracer.Start(ctx, name, trace.WithSpanKind(trace.SpanKindClient),
		trace.WithAttributes(attribute.String("db.system.name", "postgresql")))
	defer func() {
		if err != nil && !errors.Is(err, errNotFound) {
			// The class only: a driver's error text can quote row values.
			span.SetStatus(codes.Error, errClass(err))
		}
		span.End()
	}()

	actx, cancel := withLimit(ctx, s.acquire)
	conn, err := s.pool.Acquire(actx)
	cancel()
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) && ctx.Err() == nil {
			return errPoolBusy
		}
		return fmt.Errorf("acquire: %w", err)
	}
	defer conn.Release()

	qctx, cancel := withLimit(ctx, s.query)
	defer cancel()
	return fn(qctx, conn)
}

func (s *pgStore) InsertOrder(ctx context.Context, o orderRequest) (id int64, err error) {
	err = s.do(ctx, "INSERT orders", func(ctx context.Context, c *pgxpool.Conn) error {
		return c.QueryRow(ctx,
			`INSERT INTO orders (book_id, qty) SELECT $1::int, $2::int FROM pg_sleep($3) RETURNING id`,
			o.BookID, o.Qty, s.work.Seconds()).Scan(&id)
	})
	return id, err
}

func (s *pgStore) SetStatus(ctx context.Context, id int64, status string) error {
	return s.do(ctx, "UPDATE orders", func(ctx context.Context, c *pgxpool.Conn) error {
		_, err := c.Exec(ctx, `UPDATE orders SET status = $2 WHERE id = $1`, id, status)
		return err
	})
}

func (s *pgStore) Book(ctx context.Context, id int) (b book, err error) {
	err = s.do(ctx, "SELECT books", func(ctx context.Context, c *pgxpool.Conn) error {
		err := c.QueryRow(ctx, `SELECT id, title FROM books, pg_sleep($2) WHERE id = $1`,
			id, s.work.Seconds()).Scan(&b.ID, &b.Title)
		if errors.Is(err, pgx.ErrNoRows) {
			return errNotFound
		}
		return err
	})
	return b, err
}
