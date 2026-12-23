package faster

import (
	"bytes"
	"errors"
	"strings"
	"sync"
	"testing"
)

type memJournal struct {
	mu    sync.Mutex
	buf   bytes.Buffer
	syncs int
	fail  bool
}

func (m *memJournal) Write(p []byte) (int, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.buf.Write(p)
}

func (m *memJournal) Sync() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.syncs++
	if m.fail {
		return errors.New("disk")
	}
	return nil
}

// Every mode must sell exactly the stock, once, however many buyers race.
func TestReserveNeverOversells(t *testing.T) {
	for _, mode := range []Mode{Global, Narrow, Sharded} {
		t.Run(string(mode), func(t *testing.T) {
			j := &memJournal{}
			l, err := NewLedger(mode, j, 4, 25)
			if err != nil {
				t.Fatal(err)
			}
			var wg sync.WaitGroup
			var sold sync.Map
			for i := range 200 {
				wg.Go(func() {
					if _, err := l.Reserve(SKU(i%4), 1); err == nil {
						sold.Store(i, true)
					} else if !errors.Is(err, ErrSoldOut) {
						t.Error(err)
					}
				})
			}
			wg.Wait()
			n := 0
			sold.Range(func(any, any) bool { n++; return true })
			if lines := strings.Count(j.buf.String(), "\n"); n != 100 || lines != 100 || j.syncs != 100 {
				t.Fatalf("sold %d, journal lines %d, syncs %d; want 100 each", n, lines, j.syncs)
			}
		})
	}
}

func TestReserveStopsAfterAFailedSync(t *testing.T) {
	j := &memJournal{fail: true}
	l, _ := NewLedger(Narrow, j, 1, 10)
	if _, err := l.Reserve(SKU(0), 1); err == nil {
		t.Fatal("a failed sync was acknowledged")
	}
	j.fail = false
	if _, err := l.Reserve(SKU(0), 1); err == nil {
		t.Fatal("sold again after a failed sync")
	}
}

func TestReserveRejects(t *testing.T) {
	if _, err := NewLedger("other", &memJournal{}, 1, 1); err == nil {
		t.Fatal("unknown mode accepted")
	}
	l, _ := NewLedger(Global, &memJournal{}, 1, 1)
	for _, c := range []struct {
		sku string
		qty int
	}{{"nope", 1}, {SKU(0), 0}, {SKU(0), -1}} {
		if _, err := l.Reserve(c.sku, c.qty); !errors.Is(err, ErrUnknown) {
			t.Errorf("Reserve(%q, %d) = %v", c.sku, c.qty, err)
		}
	}
}
