package main

import (
	"cmp"
	"context"
	"errors"
	"slices"

	"github.com/jackc/pgx/v5"
)

type line struct {
	BookID int `json:"book_id"`
	Qty    int `json:"qty"`
}

// lockOrder sorts the lines by book. Two orders for the same two books then
// lock them in the same order, so one waits and neither deadlocks. A book named
// twice becomes one line.
func lockOrder(lines []line) []line {
	out := slices.Clone(lines)
	slices.SortFunc(out, func(a, b line) int { return cmp.Compare(a.BookID, b.BookID) })
	merged := out[:0]
	for _, l := range out {
		if n := len(merged); n > 0 && merged[n-1].BookID == l.BookID {
			merged[n-1].Qty += l.Qty
			continue
		}
		merged = append(merged, l)
	}
	return merged
}

// take removes copies from stock inside tx and returns the new row version.
// Each case is one way to do it; only read-then-write is wrong.
func (s *server) take(ctx context.Context, tx pgx.Tx, tenant string, l line) (version int, err error) {
	how := s.cfg.Strategy
	if s.cfg.isBroken("read-then-write") {
		how = "read-then-write"
	}
	switch how {
	case "atomic":
		// One statement. A second writer waits for the row, then PostgreSQL
		// checks "stock >= $3" again on the new row (READ COMMITTED).
		err = tx.QueryRow(ctx, `UPDATE books SET stock = stock - $3, version = version + 1
			WHERE tenant = $1 AND id = $2 AND stock >= $3 RETURNING version`,
			tenant, l.BookID, l.Qty).Scan(&version)
		s.pause("stock")
		if errors.Is(err, pgx.ErrNoRows) {
			return 0, errOutOfStock // or no such book: the caller learns no more
		}
		return version, err
	}

	// The other forms read first. FOR UPDATE makes a second reader wait here
	// until this transaction ends.
	query := `SELECT stock, version FROM books WHERE tenant = $1 AND id = $2`
	if how == "forupdate" {
		query += ` FOR UPDATE`
	}
	var stock int
	if err := tx.QueryRow(ctx, query, tenant, l.BookID).Scan(&stock, &version); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return 0, errOutOfStock
		}
		return 0, err
	}
	s.pause("stock") // tests stop a transaction here, between read and write
	if stock < l.Qty {
		return 0, errOutOfStock
	}
	// The new value is computed in Go from what was read. That is safe only if
	// nothing can change the row in between: a lock, a version check or
	// SERIALIZABLE. With none of the three, the other writer's update is lost.
	update := `UPDATE books SET stock = $3, version = version + 1 WHERE tenant = $1 AND id = $2`
	args := []any{tenant, l.BookID, stock - l.Qty}
	if how == "version" {
		update += ` AND version = $4`
		args = append(args, version)
	}
	tag, err := tx.Exec(ctx, update, args...)
	if err != nil {
		return 0, err
	}
	if tag.RowsAffected() == 0 {
		return 0, errVersion
	}
	return version + 1, nil
}
