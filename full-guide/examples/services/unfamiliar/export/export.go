// Package export writes a tenant's orders to CSV for the monthly download.
package export

import (
	"context"
	"encoding/csv"
	"errors"
	"fmt"
	"io"
	"strconv"
	"time"
)

// Order is one exported row.
type Order struct {
	ID    string
	Cents int64
}

// Cursor walks a result one page at a time. Later pages are fetched when
// asked for. Next returns io.EOF after the last page.
type Cursor interface {
	Next() ([]Order, error)
	Close() error
}

// Store opens a cursor over one tenant's orders. The cursor keeps ctx and
// uses it for every page, as database drivers do with query contexts.
type Store interface {
	Orders(ctx context.Context, tenant string) (Cursor, error)
}

// Exporter limits how long one export may hold a database connection.
type Exporter struct {
	Store   Store
	Timeout time.Duration
}

func (e *Exporter) open(ctx context.Context, tenant string) (Cursor, error) {
	ctx, cancel := context.WithTimeout(ctx, e.Timeout)
	defer cancel()
	cur, err := e.Store.Orders(ctx, tenant)
	if err != nil {
		return nil, fmt.Errorf("export %s: %w", tenant, err)
	}
	return cur, nil
}

// WriteCSV streams the tenant's orders to w and returns how many it wrote.
func (e *Exporter) WriteCSV(ctx context.Context, w io.Writer, tenant string) (n int, err error) {
	cur, err := e.open(ctx, tenant)
	if err != nil {
		return 0, err
	}
	defer func() { err = errors.Join(err, cur.Close()) }()

	out := csv.NewWriter(w)
	if err := out.Write([]string{"order_id", "total_cents"}); err != nil {
		return 0, err
	}
	for {
		page, err := cur.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return n, fmt.Errorf("export %s: after %d orders: %w", tenant, n, err)
		}
		for _, o := range page {
			if err := out.Write([]string{safeCell(o.ID), strconv.FormatInt(o.Cents, 10)}); err != nil {
				return n, err
			}
			n++
		}
	}
	out.Flush()
	return n, out.Error()
}

// safeCell stops a spreadsheet from reading a cell as a formula.
func safeCell(s string) string {
	if s != "" && (s[0] == '=' || s[0] == '+' || s[0] == '-' || s[0] == '@') {
		return "'" + s
	}
	return s
}
