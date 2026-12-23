package export

import (
	"context"
	"io"
	"strings"
	"testing"
	"time"
)

type pages struct{ rest [][]Order }

func (p *pages) Next() ([]Order, error) {
	if len(p.rest) == 0 {
		return nil, io.EOF
	}
	page := p.rest[0]
	p.rest = p.rest[1:]
	return page, nil
}

func (p *pages) Close() error { return nil }

type memory [][]Order

func (m memory) Orders(context.Context, string) (Cursor, error) { return &pages{rest: m}, nil }

func TestWritesEveryPage(t *testing.T) {
	e := &Exporter{Store: memory{{{"o-1", 500}}, {{"o-2", 700}}}, Timeout: time.Minute}
	var out strings.Builder
	n, err := e.WriteCSV(context.Background(), &out, "acme")
	want := "order_id,total_cents\no-1,500\no-2,700\n"
	if err != nil || n != 2 || out.String() != want {
		t.Fatalf("n %d, err %v, csv %q", n, err, out.String())
	}
}

func TestFormulaCellsAreQuoted(t *testing.T) {
	e := &Exporter{Store: memory{{{"=1+1", 1}}}, Timeout: time.Minute}
	var out strings.Builder
	if _, err := e.WriteCSV(context.Background(), &out, "acme"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "'=1+1") {
		t.Fatalf("csv %q", out.String())
	}
}
