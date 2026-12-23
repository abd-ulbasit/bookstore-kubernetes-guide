package main

import (
	"sync"
	"time"
)

type bookID struct {
	Tenant string
	ID     int
}

type book struct {
	ID      int    `json:"id"`
	Title   string `json:"title"`
	Stock   int    `json:"stock"`
	Version int    `json:"version"`
}

type entry struct {
	book    book
	expires time.Time
}

// bookCache is a cache beside the database. Its hard case: a reader loads a
// row, a writer then changes it and invalidates, and only after that does the
// reader store what it loaded.
type bookCache struct {
	ttl       time.Duration
	now       func() time.Time
	anyAge    bool // BREAK=stale-cache: store without looking at the version
	beforePut func()

	mu      sync.Mutex
	entries map[bookID]entry
	// oldest is the lowest version that may still be stored, written by
	// invalidate. A real cache would expire these marks too.
	oldest map[bookID]int
}

func newBookCache(ttl time.Duration) *bookCache {
	return &bookCache{ttl: ttl, now: time.Now, beforePut: func() {},
		entries: map[bookID]entry{}, oldest: map[bookID]int{}}
}

func (c *bookCache) get(id bookID, load func() (book, error)) (book, error) {
	c.mu.Lock()
	e, ok := c.entries[id]
	c.mu.Unlock()
	if ok && c.now().Before(e.expires) {
		return e.book, nil
	}
	b, err := load() // no lock held: a writer can commit and invalidate now
	if err != nil {
		return book{}, err
	}
	c.beforePut()
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.anyAge || b.Version >= c.oldest[id] {
		c.entries[id] = entry{book: b, expires: c.now().Add(c.ttl)}
	}
	return b, nil
}

// invalidate is called after the commit that made version.
func (c *bookCache) invalidate(id bookID, version int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.entries, id)
	c.oldest[id] = max(c.oldest[id], version)
}
