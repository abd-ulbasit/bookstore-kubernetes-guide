// Package stockwatch serves the stock of books and streams every change.
package stockwatch

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Change is one new stock level. Quantity nil means nobody has counted.
type Change struct {
	Seq      uint64    `json:"seq"`
	Book     string    `json:"book"`
	Quantity *int32    `json:"qty,omitempty"`
	Revision uint64    `json:"rev"`
	At       time.Time `json:"at"`
}

// SlowPolicy says what happens to a subscriber that does not keep up.
type SlowPolicy string

const (
	// Lockstep is BROKEN ON PURPOSE: the publisher sends to each subscriber in
	// turn under the lock, so one that stops reading stops everyone.
	Lockstep SlowPolicy = "lockstep"
	// Unbounded is also wrong: nobody waits, and the queue grows without limit.
	Unbounded SlowPolicy = "unbounded"
	// Latest keeps at most one waiting change for each book.
	Latest SlowPolicy = "latest"
	// End ends the stream when the queue is full; the client resumes.
	End SlowPolicy = "end"
)

var (
	errTokenExpired = errors.New("the server no longer has the changes after this token")
	errLagged       = errors.New("subscriber too slow")
)

// Options configures a Store. The zero value of History and Queue get defaults.
type Options struct {
	Policy  SlowPolicy
	Queue   int    // End: most changes that may wait for one subscriber
	History int    // changes kept for clients that resume
	LogFile string // empty: the changes do not survive a restart
}

// Store holds the current stock, the recent changes and the subscribers. One
// mutex guards all of it, which is what makes "subscribe and read the backlog"
// a single step: no change can fall between the two. Nothing under the mutex
// waits for a client, except in the Lockstep policy.
type Store struct {
	opts Options

	mu      sync.Mutex
	epoch   uint64
	current map[string]Change
	history []Change // ascending Seq, without holes
	subs    map[*Subscriber]struct{}
	log     *os.File

	// Atomics, so that statistics stay readable while the lock is stuck.
	head        atomic.Uint64
	subscribers atomic.Int64
	queued      atomic.Int64
}

// Subscriber is one stream's place in the Store.
type Subscriber struct {
	books  map[string]bool // nil means every book
	ready  chan struct{}   // holds one signal: the queue has something
	direct func(Change) error
	queue  []Change // ascending Seq; guarded by Store.mu
	lagged bool
}

// Ready is signalled when Take has something to return.
func (s *Subscriber) Ready() <-chan struct{} { return s.ready }

func (s *Subscriber) wants(book string) bool { return s.books == nil || s.books[book] }

// Open returns a Store, replaying the log file if there is one.
func Open(opts Options) (*Store, error) {
	if opts.Queue <= 0 {
		opts.Queue = 256
	}
	if opts.History <= 0 {
		opts.History = 100_000
	}
	switch opts.Policy {
	case "":
		opts.Policy = Latest
	case Lockstep, Unbounded, Latest, End:
	default:
		return nil, fmt.Errorf("unknown slow policy %q", opts.Policy)
	}
	s := &Store{
		opts:    opts,
		epoch:   rand.Uint64(),
		current: map[string]Change{},
		subs:    map[*Subscriber]struct{}{},
	}
	if opts.LogFile != "" {
		if err := s.openLog(opts.LogFile); err != nil {
			return nil, err
		}
	}
	return s, nil
}

// openLog reads the epoch and the changes, then leaves the file open for
// appending. A last line cut short by a crash is dropped: no subscriber saw it,
// because a change is written before it is published.
func (s *Store) openLog(path string) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	var good int64
	r := bufio.NewReader(f)
	for first := true; ; first = false {
		line, err := r.ReadBytes('\n')
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return errors.Join(err, f.Close())
		}
		if first {
			var header struct{ Epoch uint64 }
			if err := json.Unmarshal(line, &header); err != nil {
				return errors.Join(fmt.Errorf("%s: header: %w", path, err), f.Close())
			}
			s.epoch = header.Epoch
		} else {
			var c Change
			if err := json.Unmarshal(line, &c); err != nil {
				return errors.Join(fmt.Errorf("%s: %w", path, err), f.Close())
			}
			s.remember(c)
		}
		good += int64(len(line))
	}
	if err := f.Truncate(good); err != nil {
		return errors.Join(err, f.Close())
	}
	if _, err := f.Seek(good, io.SeekStart); err != nil {
		return errors.Join(err, f.Close())
	}
	if good == 0 {
		if _, err := fmt.Fprintf(f, "{\"epoch\":%d}\n", s.epoch); err != nil {
			return errors.Join(err, f.Close())
		}
	}
	s.log = f
	return nil
}

// Close closes the log file.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.log == nil {
		return nil
	}
	return s.log.Close()
}

// remember records a change in the current stock and the history.
func (s *Store) remember(c Change) {
	s.current[c.Book] = c
	s.history = append(s.history, c)
	// Trim in blocks, so that the cost per change stays constant.
	if len(s.history) >= 2*s.opts.History {
		s.history = slices.Clone(s.history[len(s.history)-s.opts.History:])
	}
	s.head.Store(c.Seq)
}

// Apply records a new stock level and hands it to every subscriber.
func (s *Store) Apply(book string, quantity *int32) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	c := Change{
		Seq:      s.head.Load() + 1,
		Book:     book,
		Quantity: quantity,
		Revision: s.current[book].Revision + 1,
		At:       time.Now(),
	}
	if s.log != nil {
		line, err := json.Marshal(c)
		if err != nil {
			return err
		}
		if _, err := s.log.Write(append(line, '\n')); err != nil {
			return err
		}
	}
	s.remember(c)
	for sub := range s.subs {
		if sub.wants(book) {
			s.offer(sub, c)
		}
	}
	return nil
}

// offer gives one change to one subscriber. The caller holds the lock.
func (s *Store) offer(sub *Subscriber, c Change) {
	switch s.opts.Policy {
	case Lockstep:
		// Send blocks while the client's flow control window is full, and every
		// other subscriber and every reader of the Store waits behind it.
		_ = sub.direct(c) // a failed stream unsubscribes itself
		return
	case Latest:
		// Remove the waiting change for this book and append the new one, never
		// replace it in place: the queue must stay in Seq order. A client that
		// resumes from the token of a later change would skip an earlier one.
		if i := slices.IndexFunc(sub.queue, func(q Change) bool { return q.Book == c.Book }); i >= 0 {
			sub.queue = slices.Delete(sub.queue, i, i+1)
			s.queued.Add(-1)
		}
	case End:
		if sub.lagged {
			return
		}
		if len(sub.queue) >= s.opts.Queue {
			s.queued.Add(-int64(len(sub.queue)))
			sub.queue, sub.lagged = nil, true
			sub.signal()
			return
		}
	}
	sub.queue = append(sub.queue, c)
	s.queued.Add(1)
	sub.signal()
}

// signal never blocks: one pending signal is enough to make the reader look.
func (s *Subscriber) signal() {
	select {
	case s.ready <- struct{}{}:
	default:
	}
}

// Get returns the current stock of a book.
func (s *Store) Get(book string) (Change, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	c, ok := s.current[book]
	return c, ok
}

// Message is a change and the token a client holds after it has processed it.
type Message struct {
	Change Change
	Token  string
}

// Subscribe registers a subscriber and returns what it must be sent first: the
// current stock, or with a token the changes after it. In the Lockstep policy
// those are sent through direct before Subscribe returns, and so is everything
// later.
func (s *Store) Subscribe(books []string, resume string, direct func(Message) error) (*Subscriber, []Message, error) {
	sub := &Subscriber{ready: make(chan struct{}, 1)}
	if len(books) > 0 {
		sub.books = map[string]bool{}
		for _, b := range books {
			sub.books[b] = true
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	var backlog []Message
	if resume == "" {
		for _, c := range s.current {
			if sub.wants(c.Book) {
				backlog = append(backlog, Message{Change: c})
			}
		}
		slices.SortFunc(backlog, func(a, b Message) int { return strings.Compare(a.Change.Book, b.Change.Book) })
		// Only the last message of the snapshot says how far the client is.
		if n := len(backlog); n > 0 {
			backlog[n-1].Token = s.Token(s.head.Load())
		}
	} else {
		t, err := parseToken(resume)
		if err != nil {
			return nil, nil, err
		}
		head := s.head.Load()
		oldest := head - uint64(len(s.history)) // the newest change not held
		if t.epoch != s.epoch || t.seq > head || t.seq < oldest {
			return nil, nil, errTokenExpired
		}
		for _, c := range s.history[t.seq-oldest:] {
			if sub.wants(c.Book) {
				backlog = append(backlog, Message{c, s.Token(c.Seq)})
			}
		}
	}
	if s.opts.Policy == Lockstep {
		sub.direct = func(c Change) error { return direct(Message{c, s.Token(c.Seq)}) }
		for _, m := range backlog {
			if err := direct(m); err != nil {
				return nil, nil, err
			}
		}
		backlog = nil
	}
	s.subs[sub] = struct{}{}
	s.subscribers.Add(1)
	return sub, backlog, nil
}

// Token is the resume token for a position in this Store's log.
func (s *Store) Token(seq uint64) string { return token{s.epoch, seq}.String() }

// Take removes and returns what is waiting for a subscriber.
func (s *Store) Take(sub *Subscriber) ([]Change, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if sub.lagged {
		return nil, errLagged
	}
	batch := sub.queue
	sub.queue = nil
	s.queued.Add(-int64(len(batch)))
	return batch, nil
}

// Unsubscribe removes a subscriber and whatever was waiting for it.
func (s *Store) Unsubscribe(sub *Subscriber) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.subs, sub)
	s.queued.Add(-int64(len(sub.queue)))
	s.subscribers.Add(-1)
}

// Stats reads the counters without the lock.
func (s *Store) Stats() (changes uint64, subscribers, queued int64) {
	return s.head.Load(), s.subscribers.Load(), s.queued.Load()
}
