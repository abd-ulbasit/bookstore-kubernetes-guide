package fakerepair

import (
	"context"
	"net/http/httptest"
	"testing"
	"time"

	"bookstore.example/node-repair/internal/repair"
)

func TestAKeyStartsOneRepair(t *testing.T) {
	now := time.Unix(0, 0)
	s := &Server{Delay: time.Minute, Now: func() time.Time { return now }}
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	c := repair.HTTP{BaseURL: srv.URL}
	for _, want := range []repair.State{repair.Running, repair.Running, repair.Done} {
		got, err := c.Repair(context.Background(), "uid-1", "n0")
		if err != nil || got != want {
			t.Fatalf("got %q %v, want %q", got, err, want)
		}
		now = now.Add(40 * time.Second)
	}
	if len(s.jobs) != 1 || s.jobs["uid-1"].Calls != 3 {
		t.Fatalf("%d repairs", len(s.jobs))
	}
}
