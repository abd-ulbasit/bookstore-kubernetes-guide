package faster

import (
	"bytes"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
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
			if lines := strings.Count(j.buf.String(), "\n"); n != 100 || lines != 100 || j.syncs > 100 {
				t.Fatalf("sold %d, journal lines %d, syncs %d; want 100, 100 and at most 100", n, lines, j.syncs)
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

// failOnce is a journal that behaves as Linux does: the first Sync reports the
// lost write, and a later one on the same open file returns nil.
type failOnce struct {
	mu      sync.Mutex
	syncs   int
	inside  chan struct{} // receives when a Sync starts
	release chan struct{}
}

func (j *failOnce) Write(p []byte) (int, error) { return len(p), nil }

func (j *failOnce) Sync() error {
	j.mu.Lock()
	j.syncs++
	first := j.syncs == 1
	j.mu.Unlock()
	j.inside <- struct{}{}
	<-j.release
	if first {
		return errors.New("EIO")
	}
	return nil
}

// A second buyer arrives while the first one's Sync is failing. Its line may
// be among the lost ones, so it must not be told the sale is durable.
func TestFailedSyncReachesEveryBuyer(t *testing.T) {
	for _, mode := range []Mode{Global, Narrow, Sharded} {
		j := &failOnce{inside: make(chan struct{}, 2), release: make(chan struct{})}
		l, _ := NewLedger(mode, j, 1, 10)
		var wg sync.WaitGroup
		errs := make([]error, 2)
		wg.Go(func() { _, errs[0] = l.Reserve(SKU(0), 1) })
		<-j.inside
		wg.Go(func() { _, errs[1] = l.Reserve(SKU(0), 1) })
		time.Sleep(50 * time.Millisecond) // let the second buyer queue
		close(j.release)
		wg.Wait()
		if errs[0] == nil || errs[1] == nil {
			t.Errorf("%s: confirmed after a failed sync: first=%v second=%v", mode, errs[0], errs[1])
		}
	}
}

// pairJournal's Sync succeeds only if a second line is written while it waits.
type pairJournal struct {
	mu     sync.Mutex
	lines  int
	second chan struct{}
}

func (j *pairJournal) Write(p []byte) (int, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.lines++; j.lines == 2 {
		close(j.second)
	}
	return len(p), nil
}

func (j *pairJournal) Sync() error {
	select {
	case <-j.second:
		return nil
	case <-time.After(2 * time.Second):
		return errors.New("nobody could write while this sync waited")
	}
}

// Holding the lock across Sync again fails this test.
func TestOthersWriteDuringASync(t *testing.T) {
	for _, mode := range []Mode{Narrow, Sharded} {
		l, _ := NewLedger(mode, &pairJournal{second: make(chan struct{})}, 1, 10)
		var wg sync.WaitGroup
		for range 2 {
			wg.Go(func() {
				if _, err := l.Reserve(SKU(0), 1); err != nil {
					t.Errorf("%s: %v", mode, err)
				}
			})
		}
		wg.Wait()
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

// A line written while a Sync runs is not covered by it: its buyer needs a
// second Sync.
func TestLateLineNeedsItsOwnSync(t *testing.T) {
	for _, mode := range []Mode{Narrow, Sharded} {
		// syncs starts at 1, so that no Sync reports the injected failure.
		j := &failOnce{inside: make(chan struct{}, 2), release: make(chan struct{}), syncs: 1}
		l, _ := NewLedger(mode, j, 1, 10)
		var wg sync.WaitGroup
		buy := func() {
			if _, err := l.Reserve(SKU(0), 1); err != nil {
				t.Errorf("%s: %v", mode, err)
			}
		}
		wg.Go(buy)
		<-j.inside
		wg.Go(buy)
		time.Sleep(50 * time.Millisecond) // let the second line be written
		close(j.release)
		wg.Wait()
		if got := j.syncs - 1; got != 2 {
			t.Errorf("%s: %d syncs for a line written during the first, want 2", mode, got)
		}
	}
}
