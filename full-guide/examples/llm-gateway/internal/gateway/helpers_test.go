package gateway

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"go.opentelemetry.io/otel/trace/noop"
	discoveryv1 "k8s.io/api/discovery/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// The tests run inside testing/synctest, where time is virtual and only
// advances when every goroutine is blocked. So nothing here may touch a real
// socket: the model server is a RoundTripper and the client a ResponseWriter.

type model struct {
	first, gap time.Duration
	pieces     int
	usage      bool

	mu        sync.Mutex
	calls     int
	generated int // pieces the model produced
	upstream  context.Context
	header    http.Header
	body      string
}

func (m *model) RoundTrip(r *http.Request) (*http.Response, error) {
	body, _ := io.ReadAll(r.Body)
	m.mu.Lock()
	m.calls++
	m.header, m.body, m.upstream = r.Header.Clone(), string(body), r.Context()
	m.mu.Unlock()
	read, write := io.Pipe()
	go func() {
		ctx := r.Context()
		wait := m.first
		for i := range m.pieces {
			select {
			case <-time.After(wait):
			case <-ctx.Done():
				write.CloseWithError(ctx.Err())
				return
			}
			wait = m.gap
			m.mu.Lock()
			m.generated++
			m.mu.Unlock()
			if _, err := fmt.Fprintf(write, "data: {\"choices\":[{\"delta\":{\"content\":\"w%d \"}}]}\n\n", i); err != nil {
				return
			}
		}
		if m.usage {
			fmt.Fprintf(write, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":%d}}\n\n", m.pieces)
		}
		fmt.Fprint(write, "data: [DONE]\n\n")
		write.Close()
	}()
	// A real transport fails a blocked read when the context ends.
	context.AfterFunc(r.Context(), func() { read.CloseWithError(context.Canceled) })
	return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: read}, nil
}

// client records what reached it and when.
type client struct {
	mu      sync.Mutex
	header  http.Header
	status  int
	buffer  strings.Builder // written, not yet flushed
	got     strings.Builder
	firstAt time.Time

	stalled  bool          // stops reading after the first write
	slow     time.Duration // how long each write takes
	leftAt   time.Time     // writes after this fail, as to a closed connection
	writes   int
	deadline time.Time
}

func newClient() *client { return &client{header: http.Header{}} }

func (c *client) Header() http.Header  { return c.header }
func (c *client) WriteHeader(code int) { c.status = code }

func (c *client) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	time.Sleep(c.slow)
	if !c.leftAt.IsZero() && !time.Now().Before(c.leftAt) {
		return 0, io.ErrClosedPipe
	}
	if c.writes++; c.stalled && c.writes > 1 {
		if c.deadline.IsZero() {
			time.Sleep(time.Hour) // nothing will ever wake this write
		}
		time.Sleep(time.Until(c.deadline))
		return 0, errDeadline
	}
	if !c.deadline.IsZero() && !time.Now().Before(c.deadline) {
		return 0, errDeadline // as on a real connection
	}
	return c.buffer.Write(p)
}

func (c *client) FlushError() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.firstAt.IsZero() && c.buffer.Len() > 0 {
		c.firstAt = time.Now()
	}
	c.got.WriteString(c.buffer.String())
	c.buffer.Reset()
	return nil
}

func (c *client) SetWriteDeadline(t time.Time) error { c.deadline = t; return nil }

func (c *client) text() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.got.String() + c.buffer.String()
}

var errDeadline = fmt.Errorf("write: %w", osDeadline)

func oneBackend() *Endpoints {
	e := NewEndpoints()
	e.put(slice("a", endpoint("model-1", true, true, false)))
	return e
}

func slice(name string, eps ...discoveryv1.Endpoint) *discoveryv1.EndpointSlice {
	port, portName := int32(8000), "http"
	return &discoveryv1.EndpointSlice{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "m", Labels: map[string]string{discoveryv1.LabelServiceName: "model"}},
		Ports:      []discoveryv1.EndpointPort{{Name: &portName, Port: &port}},
		Endpoints:  eps,
	}
}

func endpoint(ip string, ready, serving, terminating bool) discoveryv1.Endpoint {
	return discoveryv1.Endpoint{Addresses: []string{ip},
		Conditions: discoveryv1.EndpointConditions{Ready: &ready, Serving: &serving, Terminating: &terminating}}
}

func testKeys(tenants ...string) Keys {
	var k Keys
	for _, t := range tenants {
		sum := sha256.Sum256([]byte("key-" + t))
		k = append(k, struct {
			Tenant string `json:"tenant"`
			SHA256 string `json:"sha256"`
		}{t, hex.EncodeToString(sum[:])})
	}
	return k
}

// cancelled reports whether the gateway ended the upstream request.
func (m *model) cancelled() bool { return m.upstream.Err() != nil }

func newTest(cfg Config, m http.RoundTripper, logs io.Writer) (*Gateway, *prometheus.Registry) {
	r := prometheus.NewRegistry()
	return New(cfg, testKeys("chat", "batch"), oneBackend(), m, NewMetrics(r),
		slog.New(slog.NewJSONHandler(logs, nil)), noop.NewTracerProvider().Tracer("t")), r
}

func post(ctx context.Context, tenant string, maxTokens int) *http.Request {
	body := fmt.Sprintf(`{"model":"bookstore-sim","stream":true,"max_tokens":%d,"messages":[{"content":"secret words"}]}`, maxTokens)
	r, _ := http.NewRequestWithContext(ctx, http.MethodPost, "/v1/chat/completions", strings.NewReader(body))
	r.Header.Set("Authorization", "Bearer key-"+tenant)
	return r
}
