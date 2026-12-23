package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"strconv"
	"sync/atomic"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

var errNotFound = errors.New("not found")

type server struct {
	cfg   config
	log   *slog.Logger
	db    *pgxpool.Pool
	auth  *verifier
	books *bookCache
	// pause is where a test holds one transaction to let another one run.
	pause func(point string)

	committed, notified, serialization, deadlocks, conflicts atomic.Int64
}

func newServer(cfg config, log *slog.Logger, db *pgxpool.Pool, auth *verifier) *server {
	s := &server{cfg: cfg, log: log, db: db, auth: auth,
		books: newBookCache(cfg.CacheTTL), pause: func(string) {}}
	s.books.anyAge = cfg.isBroken("stale-cache")
	return s
}

// countRetry counts why transactions were run again.
func (s *server) countRetry(err error) {
	var pg *pgconn.PgError
	switch {
	case !errors.As(err, &pg):
		s.conflicts.Add(1)
	case pg.Code == "40P01":
		s.deadlocks.Add(1)
	default:
		s.serialization.Add(1)
	}
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.Handle("POST /orders", s.handle(s.createOrder))
	mux.Handle("GET /orders", s.handle(s.listOrders))
	mux.Handle("GET /books/{id}", s.handle(s.getBook))
	mux.Handle("POST /carts", s.handle(s.openCart))
	// Counters only, no data: still not something to put on a public edge.
	mux.HandleFunc("GET /stats", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]int64{
			"committed": s.committed.Load(), "notified": s.notified.Load(),
			"retried_serialization": s.serialization.Load(), "retried_deadlock": s.deadlocks.Load(),
			"retried_version": s.conflicts.Load(),
		})
	})
	return mux
}

// handle verifies the caller, sets the deadline of the request and turns the
// error a handler returns into one problem answer.
func (s *server) handle(h func(http.ResponseWriter, *http.Request, caller) error) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		who, err := s.auth.verify(r)
		if err != nil {
			writeProblem(w, errNoToken)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), s.cfg.RequestTimeout)
		defer cancel()
		if err := h(w, r.WithContext(ctx), who); err != nil {
			p := toProblem(err)
			if p.Status >= 500 {
				// The code of a database error, never its text.
				s.log.Warn("request failed", "route", r.Pattern, "sqlstate", sqlstate(err), "status", p.Status)
			}
			writeProblem(w, p)
		}
	})
}

func sqlstate(err error) string {
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		return pg.Code
	}
	return ""
}

// toProblem decides what a caller is told. The question behind each line: can
// the same request succeed later, and may it already have succeeded?
func toProblem(err error) *problem {
	var p *problem
	if errors.As(err, &p) {
		return p
	}
	switch sqlstate(err) {
	case "23505": // a unique index refused
		return errDuplicate
	case "23514": // a CHECK constraint refused; here only stock can
		return errOutOfStock
	case "40001", "40P01", "57014": // gave up after retries, or statement timeout
		return errUnavailable
	}
	// No answer from the database: a commit may or may not have happened.
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) || errors.Is(err, errVersion) {
		return errUnavailable
	}
	return errInternal
}

func (s *server) getBook(w http.ResponseWriter, r *http.Request, who caller) error {
	id, err := strconv.Atoi(r.PathValue("id"))
	if err != nil || id < 1 || id > 1<<31-1 {
		return errBadRequest
	}
	b, err := s.books.get(bookID{who.Tenant, id}, func() (book, error) {
		return s.loadBook(r.Context(), who.Tenant, id)
	})
	if errors.Is(err, errNotFound) {
		return errNoBook
	}
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, b)
	return nil
}

func (s *server) loadBook(ctx context.Context, tenant string, id int) (b book, err error) {
	err = s.inTx(ctx, tenant, pgx.ReadCommitted, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT id, title, stock, version FROM books WHERE tenant = $1 AND id = $2`,
			tenant, id).Scan(&b.ID, &b.Title, &b.Stock, &b.Version)
		if errors.Is(err, pgx.ErrNoRows) {
			return errNotFound
		}
		return err
	})
	return b, err
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
