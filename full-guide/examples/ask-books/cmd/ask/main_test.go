package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel/trace/noop"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/store"
)

type noIndex struct{}

func (noIndex) Active(context.Context) (store.Index, error) { return store.Index{}, context.Canceled }

func TestTheTokenDecidesAndBadRequestsStopEarly(t *testing.T) {
	h := handler(ask.Service{Deadline: time.Second}, noIndex{}, map[string]string{"t1": "north"})
	for _, c := range []struct {
		token, body string
		want        int
	}{
		{"", `{"question":"q"}`, http.StatusUnauthorized},
		{"wrong", `{"question":"q"}`, http.StatusUnauthorized},
		{"t1", `{"question":" "}`, http.StatusBadRequest},
		{"t1", `{"question":"` + strings.Repeat("x", 501) + `"}`, http.StatusBadRequest},
		{"t1", `{"question":"q","tenant":"south"}`, http.StatusServiceUnavailable},
	} {
		req := httptest.NewRequest(http.MethodPost, "/ask", strings.NewReader(c.body))
		req.Header.Set("Authorization", "Bearer "+c.token)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != c.want {
			t.Errorf("token %q body %.40s: %d, want %d", c.token, c.body, rec.Code, c.want)
		}
	}
}

type oneIndex struct{}

func (oneIndex) Active(context.Context) (store.Index, error) { return store.Index{}, nil }

type whoAsked struct{ tenant string }

func (w *whoAsked) Search(_ context.Context, tenant, _ string, _ []float32, _ string, _ bool, _ int) ([]store.Passage, error) {
	w.tenant = tenant
	return nil, nil
}

func post(h http.Handler, body string) int {
	req := httptest.NewRequest(http.MethodPost, "/ask", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer t1")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec.Code
}

func TestTheSearchRunsAsTheTokensTenant(t *testing.T) {
	seen := &whoAsked{}
	s := ask.Service{Store: seen, Deadline: time.Second, Tracer: noop.NewTracerProvider().Tracer("")}
	h := handler(s, oneIndex{}, map[string]string{"t1": "east"})
	if code := post(h, `{"question":"q","tenant":"south"}`); code != http.StatusOK || seen.tenant != "east" {
		t.Fatalf("%d, searched as %q", code, seen.tenant)
	}
}

// hung is a database that answers only when the caller gives up.
type hung struct{ entered chan struct{} }

func (h hung) Active(ctx context.Context) (store.Index, error) {
	h.entered <- struct{}{}
	<-ctx.Done()
	return store.Index{}, ctx.Err()
}

func TestTwoAtATimeAndAHungDatabaseLetsGo(t *testing.T) {
	db := hung{entered: make(chan struct{}, 3)}
	h := handler(ask.Service{Deadline: 300 * time.Millisecond}, db, map[string]string{"t1": "north"})
	done := make(chan int, 2)
	for range 2 {
		go func() { done <- post(h, `{"question":"q"}`) }()
		<-db.entered
	}
	if code := post(h, `{"question":"q"}`); code != http.StatusTooManyRequests {
		t.Fatalf("third request: %d", code)
	}
	for range 2 {
		select {
		case code := <-done:
			if code != http.StatusServiceUnavailable {
				t.Errorf("held request: %d", code)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("the deadline does not reach the database")
		}
	}
}
