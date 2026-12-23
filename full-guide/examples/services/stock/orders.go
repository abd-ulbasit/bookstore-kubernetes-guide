package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"
)

type orderRequest struct {
	Lines []line `json:"lines"`
}

// decodeOrder accepts exactly one JSON object with the known fields.
func decodeOrder(r io.Reader) (orderRequest, error) {
	var o orderRequest
	dec := json.NewDecoder(r)
	dec.DisallowUnknownFields()
	if err := dec.Decode(&o); err != nil {
		return o, errBadRequest
	}
	if _, err := dec.Token(); err != io.EOF || len(o.Lines) < 1 || len(o.Lines) > 10 {
		return o, errBadRequest
	}
	for _, l := range o.Lines {
		if l.BookID < 1 || l.BookID > 1<<31-1 || l.Qty < 1 || l.Qty > 100 {
			return o, errBadRequest
		}
	}
	return o, nil
}

func (s *server) createOrder(w http.ResponseWriter, r *http.Request, who caller) error {
	key, ok := parseKey(r.Header.Get("Idempotency-Key"))
	if !ok {
		return errNoKey
	}
	order, err := decodeOrder(http.MaxBytesReader(w, r.Body, 4096))
	if err != nil {
		return err
	}
	answer, replayed, err := s.place(r.Context(), who, key, order)
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "application/json")
	if replayed {
		w.Header().Set("Idempotent-Replayed", "true")
	}
	w.WriteHeader(http.StatusCreated)
	// The status is sent and the order is committed. An error returned now would
	// log a failed request and write a second status.
	_, _ = io.WriteString(w, answer)
	return nil
}

// place stores one order once. The answer is the body of the 201, the same
// bytes for the first request and for every repeat.
func (s *server) place(ctx context.Context, who caller, key string, order orderRequest) (answer string, replayed bool, err error) {
	useKey := !s.cfg.isBroken("no-key")
	outside := s.cfg.isBroken("key-outside-tx")
	hash := fingerprint(who.Subject, order)

	// The broken form: look first, in a transaction of its own. Two requests can
	// both find nothing.
	if useKey && outside {
		err = s.inTx(ctx, who.Tenant, pgx.ReadCommitted, func(tx pgx.Tx) error {
			answer, err = lookup(ctx, tx, who.Tenant, key, hash)
			return err
		})
		if err != nil || answer != "" {
			return answer, answer != "", err
		}
		s.pause("key")
	}

	iso := pgx.ReadCommitted
	if s.cfg.Strategy == "serializable" {
		iso = pgx.Serializable
	}
	lines := order.Lines
	if !s.cfg.isBroken("lock-order") {
		lines = lockOrder(lines)
	}

	var changed map[int]int // book -> new version, for the cache
	err = retry(ctx, s.cfg.Retries, s.countRetry, func() error {
		// Everything set in here is set again on each attempt.
		answer, replayed, changed = "", false, map[int]int{}
		return s.inTx(ctx, who.Tenant, iso, func(tx pgx.Tx) error {
			if useKey && !outside {
				done, err := claim(ctx, tx, who.Tenant, key, hash)
				if err != nil {
					return err
				}
				if done != "" {
					answer, replayed = done, true
					return nil
				}
				s.pause("key")
			}
			var id int64
			if err := tx.QueryRow(ctx, `INSERT INTO orders (tenant, customer) VALUES ($1, $2) RETURNING id`,
				who.Tenant, who.Subject).Scan(&id); err != nil {
				return err
			}
			if s.cfg.isBroken("notify-in-tx") {
				s.notified.Add(1) // stands in for an email: a rollback cannot unsend it
			}
			for i, l := range lines {
				version, err := s.take(ctx, tx, who.Tenant, l)
				if err != nil {
					return err // the rollback returns the key and any stock taken
				}
				changed[l.BookID] = version
				if _, err := tx.Exec(ctx, `INSERT INTO order_lines (order_id, tenant, book_id, qty)
					VALUES ($1, $2, $3, $4) ON CONFLICT (order_id, book_id) DO UPDATE SET qty = order_lines.qty + excluded.qty`,
					id, who.Tenant, l.BookID, l.Qty); err != nil {
					return err
				}
				if i == 0 {
					s.pause("line")
				}
			}
			answer = `{"order_id":` + strconv.FormatInt(id, 10) + "}\n"
			if useKey && !outside {
				if err := remember(ctx, tx, who.Tenant, key, answer); err != nil {
					return err
				}
			}
			s.crash("before-commit")
			return nil
		})
	})
	if err != nil {
		return "", false, err
	}
	if replayed {
		return answer, true, nil
	}
	s.committed.Add(1)
	if !s.cfg.isBroken("notify-in-tx") {
		s.notified.Add(1) // after the commit: once for each order
	}
	s.crash("after-commit")

	// AFTER the commit, never before: a reader between an earlier invalidation
	// and the commit would load the old row and keep it.
	for book, version := range changed {
		s.books.invalidate(bookID{who.Tenant, book}, version)
	}

	if useKey && outside {
		err = s.inTx(ctx, who.Tenant, pgx.ReadCommitted, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `INSERT INTO idempotency_keys (tenant, key, body_hash, response)
				VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING`, who.Tenant, key, hash, answer)
			return err
		})
	}
	return answer, false, err
}

// crash ends the process at a chosen point, for the lab. No deferred function
// runs, as with a killed container.
func (s *server) crash(point string) {
	if s.cfg.Crash == point {
		s.log.Warn("crashing on purpose", "point", point)
		os.Exit(3)
	}
}

type orderView struct {
	ID       int64     `json:"id"`
	Customer string    `json:"customer"`
	Created  time.Time `json:"created_at"`
	Currency string    `json:"currency,omitempty"` // only with BREAK=extra-field
}

type page struct {
	Orders []orderView `json:"orders"`
	Next   string      `json:"next_cursor,omitempty"`
}

func (s *server) listOrders(w http.ResponseWriter, r *http.Request, who caller) error {
	limit := 20
	if v := r.URL.Query().Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 100 {
			return errBadRequest
		}
		limit = n
	}
	// The first page starts after a position later than any row.
	after := cursor{Created: time.UnixMicro(maxMicro), ID: 1<<63 - 1}
	if v := r.URL.Query().Get("cursor"); v != "" {
		c, err := decodeCursor(v)
		if err != nil {
			return errBadCursor
		}
		after = c
	}
	p, err := s.page(r.Context(), who.Tenant, after, limit)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, p)
	return nil
}

func (s *server) page(ctx context.Context, tenant string, after cursor, limit int) (page, error) {
	p := page{Orders: []orderView{}}
	query := `SELECT id, customer, created_at FROM orders
		WHERE tenant = $1 AND (created_at, id) < ($2, $3) ORDER BY created_at DESC, id DESC LIMIT $4`
	args := []any{tenant, after.Created, after.ID, limit + 1}
	if s.cfg.isBroken("no-tenant-filter") {
		query = `SELECT id, customer, created_at FROM orders
			WHERE (created_at, id) < ($1, $2) ORDER BY created_at DESC, id DESC LIMIT $3`
		args = args[1:]
	}
	err := s.inTx(ctx, tenant, pgx.ReadCommitted, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, query, args...)
		if err != nil {
			return err
		}
		p.Orders, err = pgx.CollectRows(rows, func(r pgx.CollectableRow) (o orderView, err error) {
			err = r.Scan(&o.ID, &o.Customer, &o.Created)
			return o, err
		})
		return err
	})
	if err != nil {
		return p, err
	}
	// One row more than asked for says there is a next page.
	if len(p.Orders) > limit {
		p.Orders = p.Orders[:limit]
		last := p.Orders[limit-1]
		p.Next = cursor{Created: last.Created, ID: last.ID}.encode()
	}
	if s.cfg.isBroken("extra-field") {
		for i := range p.Orders {
			p.Orders[i].Currency = "EUR"
		}
	}
	return p, nil
}

// openCart is here for the partial unique index: the service does not look for
// an open cart first, it inserts and lets the database refuse (23505).
func (s *server) openCart(w http.ResponseWriter, r *http.Request, who caller) error {
	var id int64
	err := s.inTx(r.Context(), who.Tenant, pgx.ReadCommitted, func(tx pgx.Tx) error {
		return tx.QueryRow(r.Context(), `INSERT INTO carts (tenant, customer) VALUES ($1, $2) RETURNING id`,
			who.Tenant, who.Subject).Scan(&id)
	})
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusCreated, map[string]int64{"cart_id": id})
	return nil
}
