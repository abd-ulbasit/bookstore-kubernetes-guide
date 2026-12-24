package gateway

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
)

var osDeadline = os.ErrDeadlineExceeded

// serve runs one request and returns the client and how long it took.
func serve(g *Gateway, c *client, r *http.Request) time.Duration {
	start := time.Now()
	g.Handler().ServeHTTP(c, r)
	return time.Since(start)
}

func firstPiece(t *testing.T, broken string) time.Duration {
	var after time.Duration
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Broken = broken
		g, _ := newTest(cfg, &model{first: 100 * time.Millisecond, gap: time.Second, pieces: 5}, io.Discard)
		c, start := newClient(), time.Now()
		serve(g, c, post(t.Context(), "chat", 50))
		if c.firstAt.IsZero() { // never flushed: the client gets it when the handler returns
			c.firstAt = time.Now()
		}
		after = c.firstAt.Sub(start)
	})
	return after
}

func TestEveryPieceIsFlushed(t *testing.T) {
	if got := firstPiece(t, ""); got != 100*time.Millisecond {
		t.Errorf("first piece after %v, want 100ms", got)
	}
	if got := firstPiece(t, HideFlush); got != 4100*time.Millisecond {
		t.Errorf("with Flush hidden the first piece came after %v, want the whole answer", got)
	}
}

// What httputil.ReverseProxy does on its own: it flushes a text/event-stream
// response at once, through the same ResponseController, and ignores the error
// when the writer cannot.
func TestReverseProxyNeedsUnwrapToo(t *testing.T) {
	release := make(chan struct{})
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, "data: one\n\n")
		w.(http.Flusher).Flush()
		<-release
	}))
	defer backend.Close()
	defer close(release)
	target, _ := url.Parse(backend.URL)
	proxy := httputil.NewSingleHostReverseProxy(target)
	for name, wrap := range map[string]func(http.ResponseWriter) http.ResponseWriter{
		"unwrap": func(w http.ResponseWriter) http.ResponseWriter { return &statusWriter{ResponseWriter: w} },
		"opaque": func(w http.ResponseWriter) http.ResponseWriter { return opaque{w} },
	} {
		front := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { proxy.ServeHTTP(wrap(w), r) }))
		ctx, cancel := context.WithTimeout(t.Context(), 500*time.Millisecond)
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, front.URL, nil)
		res, err := http.DefaultClient.Do(req)
		arrived := false
		if err == nil {
			_, err = res.Body.Read(make([]byte, 64))
			arrived = err == nil
		}
		cancel()
		front.CloseClientConnections()
		if arrived != (name == "unwrap") {
			t.Errorf("%s: first event arrived = %v", name, arrived)
		}
	}
}

func TestClientLeavingStopsTheModel(t *testing.T) {
	for _, broken := range []string{"", Detached} {
		synctest.Test(t, func(t *testing.T) {
			cfg := Defaults()
			cfg.Broken = broken
			m := &model{gap: 100 * time.Millisecond, pieces: 100, usage: true}
			g, _ := newTest(cfg, m, io.Discard)
			ctx, leave := context.WithCancel(t.Context())
			c := newClient()
			c.leftAt = time.Now().Add(1050 * time.Millisecond)
			time.AfterFunc(1050*time.Millisecond, leave)
			took := serve(g, c, post(ctx, "chat", 100))
			synctest.Wait()
			orphaned := testutil.ToFloat64(g.metrics.orphaned)
			got := strings.Count(c.text(), `"content"`)
			if broken == "" && (took > 2*time.Second || !m.cancelled() || orphaned != 0) {
				t.Errorf("took %v, cancelled %v, orphaned %v", took, m.cancelled(), orphaned)
			}
			// Only pieces count, and the one whose write failed is in neither:
			// the usage report and [DONE] would take the sum to 101.
			if broken == Detached && (m.generated != 100 || orphaned < 80 || got+int(orphaned) >= 100) {
				t.Errorf("broken variant generated %d, client got %d, orphaned %v", m.generated, got, orphaned)
			}
		})
	}
}

func TestThreeClocks(t *testing.T) {
	for _, tc := range []struct {
		name, broken, want string
		model              *model
		status             int
		took               time.Duration
	}{
		{"healthy long answer", "", endComplete, &model{first: time.Second, gap: time.Second, pieces: 30}, 200, 30 * time.Second},
		{"no first token", "", endTTFT, &model{first: time.Hour, pieces: 1}, 504, 10 * time.Second},
		{"stalled", "", endIdle, &model{gap: time.Hour, pieces: 2}, 200, 5 * time.Second},
		{"endless", "", endTotal, &model{gap: time.Second, pieces: 1000}, 200, time.Minute},
		{"one clock waits out a dead model", OneClock, endTotal, &model{first: time.Hour, pieces: 1}, 504, time.Minute},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				cfg := Defaults()
				cfg.Total, cfg.Broken = time.Minute, tc.broken
				var logs bytes.Buffer
				g, _ := newTest(cfg, tc.model, &logs)
				c := newClient()
				c.status = 200
				took := serve(g, c, post(t.Context(), "chat", 2000))
				if took != tc.took || c.status != tc.status || !strings.Contains(logs.String(), `"end":"`+tc.want+`"`) {
					t.Errorf("took %v status %d\n%s", took, c.status, logs.String())
				}
				if tc.status == 200 && tc.want != endComplete && !strings.Contains(c.text(), tc.want) {
					t.Errorf("the client was not told why: %q", c.text()[max(0, len(c.text())-100):])
				}
				if tc.want != endComplete && strings.Contains(c.text(), "[DONE]") {
					t.Error("a cut answer must not end with [DONE]")
				}
			})
		})
	}
}

func TestStalledClientIsCutOff(t *testing.T) {
	for _, broken := range []string{"", NoWriteLimit} {
		synctest.Test(t, func(t *testing.T) {
			cfg := Defaults()
			cfg.Broken = broken
			m := &model{gap: 10 * time.Millisecond, pieces: 100}
			var logs bytes.Buffer
			g, _ := newTest(cfg, m, &logs)
			c := newClient()
			c.stalled = true
			took := serve(g, c, post(t.Context(), "chat", 100))
			synctest.Wait()
			if broken == "" && (took > 6*time.Second || !m.cancelled()) {
				t.Errorf("held the slot for %v, cancelled %v", took, m.cancelled())
			}
			if broken == "" && !strings.Contains(logs.String(), `"end":"client_slow"`) {
				t.Errorf("want the record to say client_slow:\n%s", logs.String())
			}
			if broken == NoWriteLimit && took < time.Hour {
				t.Errorf("broken variant let go after %v", took)
			}
		})
	}
}

// The write deadline is per write, but it never reaches past the clock for the
// whole answer, which cannot interrupt a blocked write by itself.
func TestWriteDeadlineStopsAtTheTotal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Total, cfg.WriteTimeout = time.Minute, time.Hour
		var logs bytes.Buffer
		g, _ := newTest(cfg, &model{gap: 10 * time.Millisecond, pieces: 100}, &logs)
		c := newClient()
		c.stalled = true
		took := serve(g, c, post(t.Context(), "chat", 100))
		if took != time.Minute+time.Second || !strings.Contains(logs.String(), `"end":"total_timeout"`) {
			t.Errorf("took %v\n%s", took, logs.String())
		}
	})
}

// The gap clock is stopped while the gateway writes, so a client that takes
// longer per write than the gap clock allows does not look like a dead model.
func TestSlowWritesAreNotAStalledModel(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cfg := Defaults()
		cfg.Idle, cfg.WriteTimeout = time.Second, 5*time.Second
		var logs bytes.Buffer
		g, _ := newTest(cfg, &model{gap: 100 * time.Millisecond, pieces: 3}, &logs)
		c := newClient()
		c.slow = 2 * time.Second
		serve(g, c, post(t.Context(), "chat", 100))
		if !strings.Contains(logs.String(), `"end":"complete"`) {
			t.Errorf("%s", logs.String())
		}
	})
}

func TestKeysInUpperCaseHexStillMatch(t *testing.T) {
	hash := strings.ToUpper(testKeys("chat")[0].SHA256)
	k, err := ParseKeys([]byte(`[{"tenant":"chat","sha256":"` + hash + `"}]`))
	if err != nil {
		t.Fatal(err)
	}
	if tenant, ok := k.Tenant(post(t.Context(), "chat", 1)); !ok || tenant != "chat" {
		t.Errorf("tenant %q %v", tenant, ok)
	}
}

func TestTenantComesFromTheKey(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		m := &model{pieces: 1, usage: true}
		var logs bytes.Buffer
		g, reg := newTest(Defaults(), m, &logs)
		r := post(t.Context(), "chat", 100000)
		r.Header.Set("X-Tenant-ID", "batch")
		const trace = "4bf92f3577b34da6a3ce929d0e0e4736"
		r.Header.Set("Traceparent", "00-"+trace+"-00f067aa0ba902b7-00")
		r.Header.Set("Tracestate", "evil=free-text")
		serve(g, newClient(), r)
		if m.header.Get("Tracestate") != "" || strings.Contains(m.header.Get("Traceparent"), trace) || strings.Contains(logs.String(), trace) {
			t.Errorf("the caller's trace was joined: %v\n%s", m.header, logs.String())
		}
		if !strings.Contains(logs.String(), `"tenant":"chat"`) || m.header.Get("X-Tenant-ID") != "" || m.header.Get("Authorization") != "" {
			t.Errorf("headers upstream %v\n%s", m.header, logs.String())
		}
		if !strings.Contains(m.body, `"max_tokens":4096`) || !strings.Contains(m.body, `"include_usage":true`) {
			t.Errorf("body upstream %s", m.body)
		}
		if strings.Contains(logs.String(), "secret words") {
			t.Error("the prompt reached the log")
		}
		if n, err := testutil.GatherAndCount(reg, "gateway_requests_total"); err != nil || n != 1 {
			t.Errorf("series %d %v", n, err)
		}
		for name, key := range map[string]string{"none": "", "wrong": "Bearer nope", "the hash itself": "Bearer " + testKeys("chat")[0].SHA256} {
			r := post(t.Context(), "chat", 1)
			r.Header.Set("Authorization", key)
			c := newClient()
			serve(g, c, r)
			if c.status != http.StatusUnauthorized {
				t.Errorf("%s: %d", name, c.status)
			}
		}
	})
}

func TestRequestIsCapped(t *testing.T) {
	cfg := Defaults()
	g, _ := newTest(cfg, &model{}, io.Discard)
	for body, want := range map[string]int{
		`{"model":"made-up","stream":true,"messages":[{"content":"a"}]}`:                               400,
		`{"model":"bookstore-sim","messages":[{"content":"a"}]}`:                                       400,
		`{"model":"bookstore-sim","stream":true,"messages":[{"content":"` + strings.Repeat("a", 1<<17): 413,
	} {
		r := post(t.Context(), "chat", 1)
		r.Body = io.NopCloser(strings.NewReader(body))
		c := newClient()
		serve(g, c, r)
		if c.status != want {
			t.Errorf("%.60s: %d, want %d", body, c.status, want)
		}
	}
	out, err := cfg.parse([]byte(`{"model":"bookstore-sim","stream":true,"n":50,"max_completion_tokens":1000000,"max_tokens":9,"messages":[{"content":"a"}]}`))
	if err != nil || strings.Contains(string(out.body), `"n":`) || strings.Contains(string(out.body), "max_completion") {
		t.Errorf("%s %v", out.body, err)
	}
}
