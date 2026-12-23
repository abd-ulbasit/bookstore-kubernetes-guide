package faster

import (
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"sync"
	"sync/atomic"
)

// Journal is where reservations are made durable. *os.File satisfies it.
type Journal interface {
	io.Writer
	Sync() error
}

// Mode says how long the lock is held and how many locks there are.
type Mode string

const (
	// Global: one lock, held until the reservation is on disk.
	Global Mode = "global"
	// Narrow: one lock, released before the wait for the disk.
	Narrow Mode = "narrow"
	// Sharded: as Narrow, with one lock for each group of titles.
	Sharded Mode = "sharded"
)

const shards = 16

var (
	ErrSoldOut = errors.New("not enough stock")
	ErrUnknown = errors.New("unknown sku")
	errBroken  = errors.New("journal failed earlier; refusing reservations")
)

// Ledger sells stock. A reservation is acknowledged only after its journal
// line is on disk.
type Ledger struct {
	mode    Mode
	journal Journal
	locks   [shards]sync.Mutex
	stock   map[string]*int // the map never changes after NewLedger; the ints do
	broken  atomic.Bool
}

// SKU is the name of title n.
func SKU(n int) string { return fmt.Sprintf("book-%07d", n) }

// NewLedger stocks titles 0..titles-1 with the same number of copies.
func NewLedger(mode Mode, j Journal, titles, copies int) (*Ledger, error) {
	if mode != Global && mode != Narrow && mode != Sharded {
		return nil, fmt.Errorf("unknown ledger mode %q", mode)
	}
	l := &Ledger{mode: mode, journal: j, stock: make(map[string]*int, titles)}
	for i := range titles {
		n := copies
		l.stock[SKU(i)] = &n
	}
	return l, nil
}

func (l *Ledger) lock(sku string) *sync.Mutex {
	if l.mode != Sharded {
		return &l.locks[0]
	}
	h := fnv.New32a()
	_, _ = io.WriteString(h, sku)
	return &l.locks[h.Sum32()%shards]
}

// Reserve takes qty copies of sku and returns how many are left.
func (l *Ledger) Reserve(sku string, qty int) (int, error) {
	stock, ok := l.stock[sku]
	if !ok || qty < 1 {
		return 0, ErrUnknown
	}
	if l.broken.Load() {
		return 0, errBroken
	}

	mu := l.lock(sku)
	mu.Lock()
	left, err := l.take(stock, sku, qty)
	if l.mode == Global {
		// The lock covers the wait for the disk: every other buyer waits too.
		defer mu.Unlock()
	} else {
		// The line is written, so the order of the journal is settled. Sync
		// flushes the whole file, including the lines written before this one,
		// so it is safe to wait for the disk without the lock.
		mu.Unlock()
	}
	if err != nil {
		return 0, err
	}
	if err := l.journal.Sync(); err != nil {
		// After a failed fsync the kernel may have dropped the data, so a
		// retry proves nothing. Stop selling.
		l.broken.Store(true)
		return 0, fmt.Errorf("sync journal: %w", err)
	}
	return left, nil
}

// take runs under the lock of sku.
func (l *Ledger) take(stock *int, sku string, qty int) (int, error) {
	if *stock < qty {
		return 0, ErrSoldOut
	}
	if _, err := fmt.Fprintf(l.journal, "%s %d %d\n", sku, qty, *stock-qty); err != nil {
		l.broken.Store(true)
		return 0, fmt.Errorf("write journal: %w", err)
	}
	*stock -= qty
	return *stock, nil
}
