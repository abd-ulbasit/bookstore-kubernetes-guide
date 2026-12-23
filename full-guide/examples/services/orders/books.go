package main

import (
	"context"
	"math/rand/v2"
	"strconv"
	"sync"
	"time"

	"golang.org/x/sync/singleflight"
)

type book struct {
	ID    int    `json:"id"`
	Title string `json:"title"`
}

// bookCache caches books that exist. It cannot grow past the catalogue,
// because a failed load stores nothing.
type bookCache struct {
	load        func(context.Context, int) (book, error)
	ttl         time.Duration
	loadTimeout time.Duration
	coalesce    bool

	group   singleflight.Group
	loads   sync.WaitGroup // callers' shared loads still running, joined at shutdown
	mu      sync.Mutex
	entries map[int]cached
}

type cached struct {
	book    book
	expires time.Time
}

func newBookCache(load func(context.Context, int) (book, error), ttl, loadTimeout time.Duration) *bookCache {
	return &bookCache{
		load: load, ttl: ttl, loadTimeout: loadTimeout, coalesce: true,
		entries: map[int]cached{},
	}
}

func (c *bookCache) get(ctx context.Context, id int) (book, error) {
	c.mu.Lock()
	e, ok := c.entries[id]
	c.mu.Unlock()
	if ok && time.Now().Before(e.expires) {
		return e.book, nil
	}
	if !c.coalesce {
		return c.fill(ctx, id)
	}

	// Counted here, in a goroutine shutdown already waits for, so Add can
	// never run at the same time as the Wait for these loads.
	c.loads.Add(1)
	ch := c.group.DoChan(strconv.Itoa(id), func() (any, error) {
		// Many callers share this one load, so it must not die with the
		// first of them: keep its values (the trace), drop its cancellation,
		// and give it a time limit of its own.
		lctx, cancel := withLimit(context.WithoutCancel(ctx), c.loadTimeout)
		defer cancel()
		return c.fill(lctx, id)
	})
	done := make(chan singleflight.Result, 1)
	go func() { // ends when the shared load ends, whoever is still waiting
		defer c.loads.Done()
		done <- <-ch
	}()
	select {
	case r := <-done:
		// An error is still shared: every waiting caller gets it.
		b, _ := r.Val.(book)
		return b, r.Err
	case <-ctx.Done(): // this caller gives up; the load goes on
		return book{}, ctx.Err()
	}
}

func (c *bookCache) fill(ctx context.Context, id int) (book, error) {
	b, err := c.load(ctx, id)
	if err != nil {
		return book{}, err
	}
	c.mu.Lock()
	c.entries[id] = cached{book: b, expires: time.Now().Add(jitter(c.ttl))}
	c.mu.Unlock()
	return b, nil
}

// jitter shortens a lifetime by up to a fifth, so entries that were filled
// together do not expire together. It never makes an entry older than ttl.
func jitter(ttl time.Duration) time.Duration {
	if ttl < 5 {
		return ttl
	}
	return ttl - rand.N(ttl/5)
}

// withLimit is context.WithTimeout, except that 0 means no limit.
func withLimit(ctx context.Context, d time.Duration) (context.Context, context.CancelFunc) {
	if d <= 0 {
		return context.WithCancel(ctx)
	}
	return context.WithTimeout(ctx, d)
}
