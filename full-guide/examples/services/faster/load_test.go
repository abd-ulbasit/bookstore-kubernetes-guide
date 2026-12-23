package faster

import (
	"context"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestQuantile(t *testing.T) {
	r := LoadResult{}
	for i := 1; i <= 100; i++ {
		r.Latencies = append(r.Latencies, time.Duration(i))
	}
	for q, want := range map[float64]time.Duration{0: 1, 0.5: 50, 0.99: 99, 1: 100} {
		if got := r.Quantile(q); got != want {
			t.Errorf("Quantile(%v) = %d, want %d", q, got, want)
		}
	}
	if (LoadResult{}).Quantile(0.5) != 0 {
		t.Error("an empty result has no latency")
	}
}

// A server stops once for 300 ms. A closed-loop client sends almost nothing
// during the stop, so it records one slow request. An open-loop client keeps
// to its schedule and records everyone who would have waited.
func TestOpenLoopSeesTheStall(t *testing.T) {
	slowShare := func(cfg LoadConfig) float64 {
		var first atomic.Bool
		gate := make(chan struct{})
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			if first.CompareAndSwap(false, true) {
				time.Sleep(300 * time.Millisecond)
				close(gate)
			}
			<-gate
		}))
		defer srv.Close()
		cfg.Method, cfg.URL, cfg.Duration = http.MethodGet, srv.URL, 600*time.Millisecond
		r := Load(context.Background(), cfg)
		if r.Errors != 0 || len(r.Latencies) == 0 {
			t.Fatalf("%+v: %s", cfg, r)
		}
		slow := 0
		for _, l := range r.Latencies {
			if l > 100*time.Millisecond {
				slow++
			}
		}
		return float64(slow) / float64(len(r.Latencies))
	}
	closed := slowShare(LoadConfig{Workers: 1})
	open := slowShare(LoadConfig{Rate: 200})
	if open < 0.2 || closed > 0.1 {
		t.Fatalf("share of requests over 100 ms: closed %.3f, open %.3f", closed, open)
	}
}

// The client is made 150 ms late once. A latency clock that starts at the send
// would not see it.
func TestOpenLoopCountsFromTheDueTime(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	defer srv.Close()
	late := false
	r := Load(context.Background(), LoadConfig{Method: "GET", URL: srv.URL, Rate: 100, Duration: 200 * time.Millisecond,
		sleep: func(d time.Duration) {
			if !late {
				late, d = true, 150*time.Millisecond
			}
			time.Sleep(d)
		}})
	if got := r.Quantile(1); got < 150*time.Millisecond {
		t.Fatalf("the client was 150 ms late and recorded at most %v", got)
	}
}

func TestLoadCountsErrorStatuses(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	defer srv.Close()
	r := Load(context.Background(), LoadConfig{Method: "GET", URL: srv.URL, Workers: 1, Duration: 50 * time.Millisecond})
	if r.Errors == 0 || len(r.Latencies) != 0 {
		t.Fatal(r)
	}
}
