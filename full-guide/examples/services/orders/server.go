package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"
)

type orderStore interface {
	Ping(context.Context) error
	InsertOrder(context.Context, orderRequest) (int64, error)
	SetStatus(context.Context, int64, string) error
	Book(context.Context, int) (book, error)
}

type eventPublisher interface {
	Publish(context.Context, []byte) error
}

type server struct {
	cfg     config
	log     *slog.Logger
	db      orderStore
	pub     eventPublisher
	books   *bookCache
	orders  *limiter
	streams *limiter

	draining atomic.Bool   // readiness is false
	stopping chan struct{} // closed when streams must end

	mu       sync.Mutex // guards closed, so Add never races with Wait
	closed   bool
	handlers sync.WaitGroup

	registry *prometheus.Registry
	duration *prometheus.HistogramVec
	queries  prometheus.Counter
	dials    prometheus.Counter
	conns    prometheus.Gauge
}

func newServer(cfg config, log *slog.Logger, db orderStore) *server {
	s := &server{
		cfg: cfg, log: log, db: db,
		stopping: make(chan struct{}),
		registry: prometheus.NewRegistry(),
		duration: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name: "http_request_duration_seconds", Help: "Time to answer a request.",
			Buckets: prometheus.DefBuckets,
		}, []string{"route", "code"}), // never a path or an ID: each value is a series
		queries: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "book_queries_total", Help: "Book lookups that reached the database."}),
		dials: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "amqp_dials_total", Help: "Connections opened to the broker."}),
		conns: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "http_open_connections", Help: "Client connections currently open."}),
		streams: newLimiter(cfg.MaxStreams, 0, 0),
	}
	s.registry.MustRegister(s.duration, s.queries, s.dials, s.conns,
		collectors.NewGoCollector(), collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))
	if !cfg.isBroken("no-admission") {
		s.orders = newLimiter(cfg.MaxInFlight, cfg.MaxQueue, cfg.QueueWait)
	}
	load := func(ctx context.Context, id int) (book, error) {
		s.queries.Inc()
		return db.Book(ctx, id)
	}
	s.books = newBookCache(load, cfg.CacheTTL, cfg.AcquireTimeout+cfg.QueryTimeout)
	s.books.coalesce = !cfg.isBroken("no-coalesce")
	return s
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	for pattern, h := range map[string]http.HandlerFunc{
		"POST /orders":       s.createOrder,
		"GET /orders/stream": s.stream,
		"GET /books/{id}":    s.getBook,
	} {
		mux.Handle(pattern, s.instrument(pattern, h))
	}
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})
	mux.HandleFunc("GET /readyz", s.ready)
	mux.Handle("GET /metrics", promhttp.HandlerFor(s.registry, promhttp.HandlerOpts{}))
	return mux
}

// instrument wraps a route with a span, the duration histogram and the count
// of handlers that shutdown must wait for.
func (s *server) instrument(route string, h http.HandlerFunc) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			s.refuse(w)
			return
		}
		s.handlers.Add(1)
		s.mu.Unlock()
		defer s.handlers.Done()

		if s.draining.Load() {
			// Tell a kept-alive client to open its next request elsewhere.
			w.Header().Set("Connection", "close")
		}

		start := time.Now()
		ctx := otel.GetTextMapPropagator().Extract(r.Context(), propagation.HeaderCarrier(r.Header))
		opts := []trace.SpanStartOption{trace.WithSpanKind(trace.SpanKindServer)}
		if remote := trace.SpanContextFromContext(ctx); s.cfg.PublicEdge && remote.IsValid() {
			// An outside caller must not choose our trace ID or force our
			// sampling. Start a new trace and keep theirs as a link.
			opts = append(opts, trace.WithNewRoot(), trace.WithLinks(trace.Link{SpanContext: remote}))
		}
		ctx, span := tracer.Start(ctx, route, opts...)
		defer span.End()

		rec := &recorder{ResponseWriter: w, status: http.StatusOK}
		h(rec, r.WithContext(ctx))

		span.SetAttributes(attribute.Int("http.response.status_code", rec.status))
		if rec.status >= 500 {
			span.SetStatus(codes.Error, "")
		}
		s.duration.WithLabelValues(route, strconv.Itoa(rec.status)).Observe(time.Since(start).Seconds())
	})
}

// recorder remembers the status code. Unwrap matters: without it,
// http.ResponseController cannot reach the connection through the wrapper,
// and every deadline call returns ErrNotSupported.
type recorder struct {
	http.ResponseWriter
	status int
}

func (r *recorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func (r *recorder) Unwrap() http.ResponseWriter { return r.ResponseWriter }

type orderRequest struct {
	BookID int `json:"book_id"`
	Qty    int `json:"qty"`
}

var errInvalid = errors.New("book_id and qty must be above 0, qty at most 100")

// decodeOrder accepts exactly one JSON object with the two known fields.
func decodeOrder(r io.Reader) (orderRequest, error) {
	var o orderRequest
	dec := json.NewDecoder(r)
	dec.DisallowUnknownFields()
	if err := dec.Decode(&o); err != nil {
		return orderRequest{}, fmt.Errorf("decode: %w", err)
	}
	if _, err := dec.Token(); err != io.EOF {
		return orderRequest{}, errors.Join(errors.New("data after the object"), err)
	}
	if o.BookID < 1 || o.BookID > 1<<31-1 || o.Qty < 1 || o.Qty > 100 {
		return orderRequest{}, errInvalid
	}
	return o, nil
}

func (s *server) createOrder(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := withLimit(r.Context(), s.cfg.RequestTimeout)
	defer cancel()

	// Read the body before taking a slot: a slow sender must not be able to
	// occupy the places meant for work.
	if s.cfg.BodyTimeout > 0 {
		err := http.NewResponseController(w).SetReadDeadline(time.Now().Add(s.cfg.BodyTimeout))
		if err != nil {
			s.fail(ctx, w, "set read deadline", err)
			return
		}
	}
	order, err := decodeOrder(http.MaxBytesReader(w, r.Body, 4096))
	if err != nil {
		var tooBig *http.MaxBytesError
		var netErr net.Error
		switch {
		case errors.As(err, &tooBig):
			writeError(w, http.StatusRequestEntityTooLarge, "body too large")
		case errors.As(err, &netErr) && netErr.Timeout():
			writeError(w, http.StatusRequestTimeout, "body not received in time")
		default:
			// The decoder's text echoes the input, so it is not sent back.
			writeError(w, http.StatusBadRequest, "invalid order")
		}
		return
	}

	release, err := s.orders.acquire(ctx)
	if err != nil {
		// Debug only: under overload this is one line for each refusal.
		s.log.DebugContext(ctx, "refused by the limiter", "error_class", errClass(err))
		s.refuse(w)
		return
	}
	defer release()

	id, err := s.db.InsertOrder(ctx, order)
	if err != nil {
		s.fail(ctx, w, "insert order", err)
		return
	}
	status := s.announce(ctx, id, order)
	s.log.InfoContext(ctx, "order placed", "order_id", id, "event", status)
	writeJSON(w, http.StatusCreated, map[string]any{"order_id": id, "event": status})
}

// announce publishes the event and records how that ended. The order is
// already stored, so a caller who hangs up must not stop either step: both run
// detached from the request's cancellation, each with its own time limit.
//
// A crash between the insert and the publish still loses the event and leaves
// the row "pending". Closing that gap needs an outbox (chapter 13.06).
func (s *server) announce(ctx context.Context, id int64, o orderRequest) string {
	status := "published"
	body, _ := json.Marshal(map[string]any{"order_id": id, "book_id": o.BookID, "qty": o.Qty})
	if s.pub == nil {
		return "disabled"
	}
	pctx, cancel := withLimit(context.WithoutCancel(ctx), s.cfg.PublishTimeout)
	defer cancel()
	if err := s.pub.Publish(pctx, body); err != nil {
		status = "publish_failed"
		s.log.WarnContext(ctx, "publish order event", "order_id", id, "error_class", errClass(err))
	}
	sctx, cancel := withLimit(context.WithoutCancel(ctx), s.cfg.SettleTimeout)
	defer cancel()
	if err := s.db.SetStatus(sctx, id, status); err != nil {
		s.log.ErrorContext(ctx, "record order status", "order_id", id, "error_class", errClass(err))
	}
	return status
}

func (s *server) getBook(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := withLimit(r.Context(), s.cfg.RequestTimeout)
	defer cancel()
	id, err := strconv.Atoi(r.PathValue("id"))
	if err != nil || id < 1 || id > 1<<31-1 {
		writeError(w, http.StatusBadRequest, "invalid book id")
		return
	}
	b, err := s.books.get(ctx, id)
	if errors.Is(err, errNotFound) {
		writeError(w, http.StatusNotFound, "no such book")
		return
	}
	if err != nil {
		s.fail(ctx, w, "get book", err)
		return
	}
	writeJSON(w, http.StatusOK, b)
}

// stream sends a line every half second. One server-wide WriteTimeout cannot
// serve it: the value that protects a short answer cuts a long one off. So
// the deadline moves forward before every write, and a reader that stops
// reading still loses the connection.
func (s *server) stream(w http.ResponseWriter, r *http.Request) {
	release, err := s.streams.acquire(r.Context())
	if err != nil {
		s.refuse(w)
		return
	}
	defer release()

	n, err := strconv.Atoi(r.URL.Query().Get("n"))
	if err != nil || n < 1 || n > 600 {
		n = 10
	}
	rc := http.NewResponseController(w)
	tick := time.NewTicker(500 * time.Millisecond)
	defer tick.Stop()
	w.Header().Set("Content-Type", "text/plain")
	for i := 1; i <= n; i++ {
		if !s.cfg.isBroken("global-write-timeout") {
			if err := rc.SetWriteDeadline(time.Now().Add(s.cfg.WriteTimeout)); err != nil {
				return
			}
		}
		if _, err := fmt.Fprintf(w, "line %d of %d\n", i, n); err != nil {
			return
		}
		if err := rc.Flush(); err != nil {
			return
		}
		select {
		case <-r.Context().Done():
			return
		case <-s.stopping:
			if !s.cfg.isBroken("naive-shutdown") {
				_, _ = fmt.Fprintln(w, "server stopping, reconnect")
				return
			}
			<-tick.C
		case <-tick.C:
		}
	}
}

func (s *server) ready(w http.ResponseWriter, r *http.Request) {
	if s.draining.Load() {
		writeError(w, http.StatusServiceUnavailable, "shutting down")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Second)
	defer cancel()
	if err := s.db.Ping(ctx); err != nil {
		writeError(w, http.StatusServiceUnavailable, "database unavailable")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

func (s *server) refuse(w http.ResponseWriter) {
	w.Header().Set("Retry-After", "1")
	writeError(w, http.StatusServiceUnavailable, "busy, retry later")
}

// fail logs the class of an error and answers without any of its text. A
// timeout or a full pool is 503: the caller may try again. An insert that
// timed out may still have committed, so a retried POST needs an idempotency
// key before it is safe.
func (s *server) fail(ctx context.Context, w http.ResponseWriter, what string, err error) {
	class := errClass(err)
	s.log.WarnContext(ctx, what, "error_class", class)
	if class == "timeout" || class == "pool_busy" || class == "canceled" {
		s.refuse(w)
		return
	}
	writeError(w, http.StatusInternalServerError, "internal error")
}

func writeError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
