package main

import (
	"bufio"
	"context"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

var quiet = slog.New(slog.NewTextHandler(io.Discard, nil))

// fakeStore takes insert long for each order and remembers each status.
type fakeStore struct {
	insert   time.Duration
	mu       sync.Mutex
	statuses []string
}

func (f *fakeStore) Ping(context.Context) error { return nil }
func (f *fakeStore) InsertOrder(ctx context.Context, _ orderRequest) (int64, error) {
	select {
	case <-time.After(f.insert):
		return 1, nil
	case <-ctx.Done():
		return 0, ctx.Err()
	}
}
func (f *fakeStore) SetStatus(ctx context.Context, _ int64, s string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	f.statuses = append(f.statuses, s)
	return nil
}
func (f *fakeStore) Book(context.Context, int) (book, error) { return book{}, errNotFound }

type publishFunc func(context.Context) error

func (p publishFunc) Publish(ctx context.Context, _ []byte) error { return p(ctx) }

const order = `{"book_id":1,"qty":1}`

// A real TCP connection, because read deadlines belong to the connection.
func TestSlowBodyIsCutOff(t *testing.T) {
	cfg := defaultConfig()
	cfg.BodyTimeout = 100 * time.Millisecond
	s := newServer(cfg, quiet, &fakeStore{})
	ts := httptest.NewServer(s.routes())
	defer ts.Close()

	conn, err := net.Dial("tcp", ts.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close() }()
	_, _ = io.WriteString(conn, "POST /orders HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n{")
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	line, err := bufio.NewReader(conn).ReadString('\n')
	if !strings.Contains(line, "408") {
		t.Fatalf("answer = %q, %v; want 408", line, err)
	}
}

// The read deadline is for the body. A handler that has read its body and runs
// past the deadline must not be cancelled. (A deadline that fires during the
// read does cancel the request's context.)
func TestReadDeadlineDoesNotCancelTheRequest(t *testing.T) {
	cfg := defaultConfig()
	cfg.BodyTimeout = 50 * time.Millisecond
	s := newServer(cfg, quiet, &fakeStore{insert: 200 * time.Millisecond})
	ts := httptest.NewServer(s.routes())
	defer ts.Close()
	resp, err := http.Post(ts.URL+"/orders", "application/json", strings.NewReader(order))
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("status = %d", resp.StatusCode)
	}
}

func TestOverloadIsRefused(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cfg := defaultConfig()
		cfg.MaxInFlight, cfg.MaxQueue, cfg.BodyTimeout = 1, 1, 0
		s := newServer(cfg, quiet, &fakeStore{insert: 500 * time.Millisecond})
		h := s.routes()
		recs := make([]*httptest.ResponseRecorder, 3)
		var wg sync.WaitGroup
		for i := range recs {
			recs[i] = httptest.NewRecorder()
			wg.Go(func() {
				h.ServeHTTP(recs[i], httptest.NewRequest("POST", "/orders", strings.NewReader(order)))
			})
			synctest.Wait()
		}
		wg.Wait()
		for i, want := range []int{201, 503, 503} {
			if recs[i].Code != want {
				t.Errorf("request %d: %d, want %d", i, recs[i].Code, want)
			}
		}
		if recs[2].Header().Get("Retry-After") == "" {
			t.Error("a refusal carries no Retry-After")
		}
	})
}

// A caller that hangs up during the publish must still get its order's status
// recorded.
func TestStatusIsRecordedAfterTheCallerLeaves(t *testing.T) {
	db := &fakeStore{}
	s := newServer(defaultConfig(), quiet, db)
	ctx, cancel := context.WithCancel(t.Context())
	s.pub = publishFunc(func(pctx context.Context) error {
		cancel() // the caller leaves now
		return pctx.Err()
	})
	if got := s.announce(ctx, 1, orderRequest{}); got != "published" {
		t.Fatalf("announce = %q", got)
	}
	if len(db.statuses) != 1 || db.statuses[0] != "published" {
		t.Fatalf("statuses = %v", db.statuses)
	}
}

// startServer runs serve on a loopback port. stop sends the shutdown signal
// and returns what serve returned.
func startServer(t *testing.T, s *server) (url string, stop func() <-chan error) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- s.serve(ctx, ln) }()
	return "http://" + ln.Addr().String(), func() <-chan error { cancel(); return done }
}

func post(url string) <-chan int {
	code := make(chan int, 1)
	go func() {
		resp, err := http.Post(url+"/orders", "application/json", strings.NewReader(order))
		if err != nil {
			code <- 0
			return
		}
		_ = resp.Body.Close()
		code <- resp.StatusCode
	}()
	return code
}

func TestShutdownFinishesRequestsInFlight(t *testing.T) {
	cfg := defaultConfig()
	cfg.DrainDelay = 100 * time.Millisecond
	s := newServer(cfg, quiet, &fakeStore{insert: 300 * time.Millisecond})
	url, stop := startServer(t, s)
	code := post(url)
	time.Sleep(50 * time.Millisecond)
	done := stop()
	time.Sleep(30 * time.Millisecond)

	resp, err := http.Get(url + "/readyz") // still served during the delay
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Errorf("readyz while draining = %d", resp.StatusCode)
	}
	if got := <-code; got != http.StatusCreated {
		t.Errorf("request in flight got %d", got)
	}
	if err := <-done; err != nil {
		t.Errorf("serve = %v", err)
	}
}

func TestOversizedBodyIsRefused(t *testing.T) {
	s := newServer(defaultConfig(), quiet, &fakeStore{})
	ts := httptest.NewServer(s.routes())
	defer ts.Close()
	resp, err := http.Post(ts.URL+"/orders", "application/json",
		strings.NewReader(strings.Repeat(" ", 5000)))
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("status = %d, want 413", resp.StatusCode)
	}
}

// slowToStop blocks until it is cancelled, then takes a while to return.
type slowToStop struct {
	fakeStore
	returned atomic.Bool
}

func (s *slowToStop) InsertOrder(ctx context.Context, _ orderRequest) (int64, error) {
	<-ctx.Done()
	// Longer than the last Shutdown waits, so only the join covers it.
	time.Sleep(1500 * time.Millisecond)
	s.returned.Store(true)
	return 0, ctx.Err()
}

// A request that outlives the shutdown timeout is cancelled, waited for and
// still answered.
func TestShutdownCancelsStragglers(t *testing.T) {
	cfg := defaultConfig()
	cfg.DrainDelay, cfg.ShutdownTimeout = 0, 100*time.Millisecond
	cfg.RequestTimeout = 0
	db := &slowToStop{}
	s := newServer(cfg, quiet, db)
	url, stop := startServer(t, s)
	code := post(url)
	time.Sleep(50 * time.Millisecond)
	if err := <-stop(); err == nil {
		t.Error("serve reported a clean shutdown after cancelling a request")
	}
	if !db.returned.Load() {
		t.Error("serve returned before the cancelled handler did")
	}
	if got := <-code; got != http.StatusServiceUnavailable {
		t.Errorf("the cancelled request got %d, want 503", got)
	}
}
