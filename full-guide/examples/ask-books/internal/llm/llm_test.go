package llm

import (
	"context"
	"math"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestEmbedReturnsUnitVectorsInInputOrder(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"data":[{"index":1,"embedding":[0,2]},{"index":0,"embedding":[3,4]}]}`))
	}))
	defer s.Close()
	v, err := Client{URL: s.URL}.Embed(context.Background(), []string{"a", "b"})
	if err != nil {
		t.Fatal(err)
	}
	if math.Abs(float64(v[0][0])-0.6) > 1e-6 || v[1][1] != 1 {
		t.Fatalf("got %v", v)
	}
}

func TestChatObeysTheDeadline(t *testing.T) {
	release := make(chan struct{})
	s := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { <-release }))
	defer s.Close()
	defer close(release)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if _, err := (Client{URL: s.URL}).Chat(ctx, "s", "u"); err == nil {
		t.Fatal("want a deadline error")
	}
}

func TestAnErrorStatusIsAnError(t *testing.T) {
	s := httptest.NewServer(http.NotFoundHandler())
	defer s.Close()
	if _, err := (Client{URL: s.URL}).Chat(context.Background(), "s", "u"); err == nil {
		t.Fatal("want an error")
	}
}
