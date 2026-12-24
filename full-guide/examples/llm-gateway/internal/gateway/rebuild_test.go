//go:build rebuild

package gateway

import (
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"
	"testing/synctest"

	"github.com/prometheus/client_golang/prometheus"
	"go.opentelemetry.io/otel/trace/noop"
)

// flaky answers by the order of the calls: the first `failures` of them fail in
// the way `how` says, the rest work.
type flaky struct {
	mu       sync.Mutex
	failures int
	how      string // "refuse", "503" or "break" (after the first piece)
	calls    []string
}

func (f *flaky) RoundTrip(r *http.Request) (*http.Response, error) {
	f.mu.Lock()
	f.calls = append(f.calls, r.URL.Host)
	bad := len(f.calls) <= f.failures
	f.mu.Unlock()
	piece := "data: {\"choices\":[{\"delta\":{\"content\":\"w \"}}]}\n\n"
	ok := func(body io.Reader) (*http.Response, error) {
		return &http.Response{StatusCode: 200, Header: http.Header{}, Body: io.NopCloser(body)}, nil
	}
	switch {
	case !bad:
		return ok(strings.NewReader(piece + "data: [DONE]\n\n"))
	case f.how == "refuse":
		return nil, errors.New("connection refused")
	case f.how == "503":
		return &http.Response{StatusCode: 503, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(""))}, nil
	default:
		return ok(io.MultiReader(strings.NewReader(piece), broken{}))
	}
}

type broken struct{}

func (broken) Read([]byte) (int, error) { return 0, errors.New("connection reset") }

func retryGateway(f *flaky) *Gateway {
	e := NewEndpoints()
	e.put(slice("a", endpoint("model-1", true, true, false), endpoint("model-2", true, true, false), endpoint("model-3", true, true, false)))
	return New(Defaults(), testKeys("chat"), e, f, NewMetrics(prometheus.NewRegistry()),
		slog.New(slog.DiscardHandler), noop.NewTracerProvider().Tracer("t"))
}

func ask(t *testing.T, g *Gateway) *client {
	c := newClient()
	c.status = 200
	serve(g, c, post(t.Context(), "chat", 10))
	return c
}

func TestRetryBeforeTheFirstByte(t *testing.T) {
	for _, how := range []string{"refuse", "503"} {
		synctest.Test(t, func(t *testing.T) {
			f := &flaky{failures: 1, how: how}
			c := ask(t, retryGateway(f))
			if c.status != 200 || !strings.Contains(c.text(), "[DONE]") || strings.Contains(c.text(), "error") {
				t.Errorf("%s: status %d, %q", how, c.status, c.text())
			}
			if len(f.calls) != 2 || f.calls[0] == f.calls[1] {
				t.Errorf("%s: calls %v, want two different model servers", how, f.calls)
			}
		})
	}
}

func TestRetryNeverAfterTheFirstByte(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := &flaky{failures: 1, how: "break"}
		c := ask(t, retryGateway(f))
		if len(f.calls) != 1 || strings.Contains(c.text(), "[DONE]") {
			t.Errorf("calls %v, %q", f.calls, c.text())
		}
	})
}

func TestRetryOnlyOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := &flaky{failures: 100, how: "503"}
		c := ask(t, retryGateway(f))
		if len(f.calls) != 2 || c.status != 502 {
			t.Errorf("calls %d, status %d", len(f.calls), c.status)
		}
	})
}

// With every model server failing, a retry per request doubles the load on
// them. The budget: one retry for each ten requests, and a burst of ten.
func TestRetryBudget(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := &flaky{failures: 1000, how: "refuse"}
		g := retryGateway(f)
		for range 200 {
			ask(t, g)
		}
		if n := len(f.calls); n < 215 || n > 231 {
			t.Errorf("200 requests made %d calls, want between 215 and 231", n)
		}
	})
}
