package main

import (
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

func broken(name string) bool {
	return slices.Contains(strings.Split(os.Getenv("STOCK_BREAK"), ","), name)
}

// TestSlowReaderDoesNotStoreAnOldValue forces the order: a reader loads, a
// writer commits and invalidates, the reader stores. The clock is a variable,
// so "how long is the answer wrong" is counted, not waited for.
func TestSlowReaderDoesNotStoreAnOldValue(t *testing.T) {
	now := time.Unix(0, 0)
	c := newBookCache(30 * time.Second)
	c.now = func() time.Time { return now }
	c.anyAge = broken("stale-cache")

	row := book{ID: 1, Stock: 1, Version: 1} // the database
	id := bookID{"north", 1}
	loaded, stored := make(chan struct{}), make(chan struct{})
	written := make(chan struct{})
	c.beforePut = func() {
		c.beforePut = func() {}
		close(loaded)
		<-written
	}
	load := func() (book, error) { return row, nil }
	go func() {
		defer close(stored)
		_, _ = c.get(id, load) // loads stock 1, then waits before storing
	}()
	<-loaded
	row = book{ID: 1, Stock: 0, Version: 2} // the writer commits
	c.invalidate(id, row.Version)
	close(written)
	<-stored

	wrong := 0
	for range 120 { // one read each second of the fake clock
		if b, _ := c.get(id, load); b.Stock != row.Stock {
			wrong++
		}
		now = now.Add(time.Second)
	}
	t.Logf("wrong answers: %d of 120, one read each second", wrong)
	if wrong != 0 {
		t.Errorf("the cache answered with a sold copy for %d seconds after the commit", wrong)
	}
}
