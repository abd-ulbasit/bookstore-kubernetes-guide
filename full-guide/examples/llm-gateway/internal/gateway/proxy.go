package gateway

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"

	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"
)

// Gateway serves POST /v1/chat/completions.
type Gateway struct {
	cfg       Config
	keys      Keys
	endpoints *Endpoints
	upstream  http.RoundTripper
	sched     *scheduler
	budget    *budget
	metrics   *Metrics
	log       *slog.Logger
	tracer    trace.Tracer
}

// New builds a gateway. upstream carries the requests to the model servers.
func New(cfg Config, keys Keys, e *Endpoints, upstream http.RoundTripper, m *Metrics, log *slog.Logger, tracer trace.Tracer) *Gateway {
	return &Gateway{cfg: cfg, keys: keys, endpoints: e, upstream: upstream,
		sched: newScheduler(cfg), budget: newBudget(cfg), metrics: m, log: log, tracer: tracer}
}

// Handler is the public side of the gateway.
func (g *Gateway) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/chat/completions", g.completions)
	return g.accessLog(mux)
}

func (g *Gateway) refuse(w http.ResponseWriter, tenant string, code int, retryAfter time.Duration, why string) {
	g.metrics.refused.WithLabelValues(tenant, strconv.Itoa(code)).Inc()
	if retryAfter > 0 {
		w.Header().Set("Retry-After", strconv.Itoa(int(math.Ceil(retryAfter.Seconds()))))
	}
	writeError(w, code, why)
}

func writeError(w http.ResponseWriter, code int, why string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	fmt.Fprintf(w, "{\"error\":{\"message\":%q}}\n", why)
}

func (g *Gateway) completions(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	tenant, ok := g.keys.Tenant(r)
	if !ok {
		g.refuse(w, "", http.StatusUnauthorized, 0, "unknown API key")
		return
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, g.cfg.MaxBody))
	if err != nil {
		code := http.StatusBadRequest
		if _, tooBig := errors.AsType[*http.MaxBytesError](err); tooBig {
			code = http.StatusRequestEntityTooLarge
		}
		g.refuse(w, tenant, code, 0, "cannot read the body")
		return
	}
	req, err := g.cfg.parse(raw)
	if err != nil {
		g.refuse(w, tenant, http.StatusBadRequest, 0, err.Error())
		return
	}

	// Money before capacity: a tenant with no budget never takes a queue place.
	settle, retry := g.budget.reserve(tenant, req.estimate())
	if settle == nil {
		g.refuse(w, tenant, http.StatusTooManyRequests, retry, "token budget used up")
		return
	}
	spent := 0 // what settle is told; it stays 0 if no model server is reached
	defer func() { settle(spent) }()

	release, err := g.sched.acquire(r.Context(), tenant, req.estimate(), g.cfg.QueueWait)
	queued := time.Since(start)
	switch {
	case errors.Is(err, errTenantFull):
		g.refuse(w, tenant, http.StatusTooManyRequests, time.Second, err.Error())
		return
	case errors.Is(err, errAllFull), errors.Is(err, errQueueWait):
		g.refuse(w, tenant, http.StatusServiceUnavailable, 5*time.Second, err.Error())
		return
	case err != nil: // the client left while waiting
		return
	}
	defer func() { release(spent) }()
	g.metrics.inflight.Inc()
	defer g.metrics.inflight.Dec()
	g.metrics.queue.WithLabelValues(tenant).Observe(queued.Seconds())
	w.Header().Set("X-Queue-Wait-Ms", strconv.FormatInt(queued.Milliseconds(), 10))

	// A public edge starts its own trace. Joining the caller's would send the
	// caller's trace headers to the model server and let its sampling flag
	// switch the span off.
	ctx, span := g.tracer.Start(r.Context(), "chat "+req.model, trace.WithSpanKind(trace.SpanKindClient))
	rec := record{tenant: tenant, model: req.model, queued: queued}
	defer func() {
		rec.total = time.Since(start)
		g.report(context.WithoutCancel(ctx), span, rec)
	}()

	backend, err := g.endpoints.Pick()
	if err != nil {
		rec.end = endUpstream
		g.refuse(w, tenant, http.StatusServiceUnavailable, time.Second, err.Error())
		return
	}
	g.stream(ctx, start, w, backend, req, &rec)
	spent = rec.tokensIn + rec.tokensOut
}

// The causes a clock cancels the upstream request with. context.Cause tells
// them apart from the client leaving.
var (
	errTTFT  = errors.New("no first token in time")
	errIdle  = errors.New("the model server stopped sending")
	errTotal = errors.New("the answer took too long")
)

// stream calls the model server and passes its events to the client.
func (g *Gateway) stream(parent context.Context, started time.Time, w http.ResponseWriter, b Backend, req completion, rec *record) {
	rec.backend = b.Pod

	// parent is the client's request: it ends when the client goes away, and
	// cancelling the upstream request is what makes the model server stop.
	base := parent
	if g.cfg.broken(Detached) {
		base = context.WithoutCancel(parent)
	}
	ctx, cancel := context.WithCancelCause(base)
	defer cancel(nil)

	// Three clocks. A model may queue for seconds before its first token, then
	// sends one every few milliseconds, for minutes. No single duration is
	// both long enough for a good answer and short enough to catch a dead one.
	total := time.AfterFunc(g.cfg.Total, func() { cancel(errTotal) })
	defer total.Stop()
	first, idle := g.cfg.TTFT, g.cfg.Idle
	if g.cfg.broken(OneClock) {
		first, idle = 2*g.cfg.Total, 2*g.cfg.Total // the total clock always wins
	}
	gap := time.AfterFunc(first, func() { cancel(errTTFT) })
	defer func() { gap.Stop() }()

	start := time.Now()
	pieces := 0
	// end names the reason the model server's side of the request stopped.
	end := func() {
		switch cause := context.Cause(ctx); {
		case errors.Is(cause, errTTFT):
			rec.end = endTTFT
		case errors.Is(cause, errIdle):
			rec.end = endIdle
		case errors.Is(cause, errTotal):
			rec.end = endTotal
		case parent.Err() != nil:
			rec.end = endClientGone
		default:
			rec.end = endUpstream
		}
	}
	// Without a usage report the model server still did this work, so the
	// tenant still pays: the prompt estimate and the pieces we saw.
	defer func() {
		if rec.tokensOut == 0 && rec.tokensIn == 0 && (pieces > 0 || rec.end != endUpstream) {
			rec.tokensIn, rec.tokensOut, rec.estimated = req.prompt, pieces, true
		}
	}()

	// A new request, not a copy of the client's: none of its headers go
	// upstream, so none can be used to claim anything there.
	up, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://"+b.Addr+"/v1/chat/completions", bytes.NewReader(req.body))
	if err != nil {
		end()
		writeError(w, http.StatusBadGateway, "cannot reach the model server")
		return
	}
	up.Header.Set("Content-Type", "application/json")
	propagation.TraceContext{}.Inject(ctx, propagation.HeaderCarrier(up.Header))
	res, err := g.upstream.RoundTrip(up)
	if err != nil {
		g.log.Warn("upstream", "backend", b.Pod, "error", withoutAddresses(err))
		end()
		g.fail(w, rec.end)
		return
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		rec.end = endUpstream
		writeError(w, http.StatusBadGateway, "the model server answered "+strconv.Itoa(res.StatusCode))
		return
	}

	rc := http.NewResponseController(w)
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")

	events := newEventReader(res.Body)
	sent, gone := false, false
	for {
		ev, err := events.next()
		// The gap clock runs only while we wait for the model server, so a
		// slow client is not mistaken for a stalled model. The first clock
		// keeps running over events that carry no text.
		if ev.piece || pieces > 0 {
			gap.Stop()
		}
		if err != nil {
			// EOF before [DONE] is a cut answer, not a short one.
			end()
			if !gone {
				g.fail(w, rec.end, sent)
			}
			return
		}
		if ev.piece {
			if pieces++; pieces == 1 {
				rec.ttft = time.Since(start)
			}
		}
		if ev.usage != nil {
			rec.tokensIn, rec.tokensOut = ev.usage.Prompt, ev.usage.Completion
		}
		if gone {
			if ev.piece {
				g.metrics.orphaned.Inc()
			}
		} else if err := g.send(rc, w, ev.raw, started.Add(g.cfg.Total+time.Second)); err != nil {
			// A failed write is about the client, whatever the context says:
			// the server cancels it when a write fails.
			switch {
			case !errors.Is(err, os.ErrDeadlineExceeded):
				rec.end = endClientGone
			case time.Since(started) >= g.cfg.Total:
				rec.end = endTotal
			default:
				rec.end = endClientSlow
			}
			if !g.cfg.broken(Detached) {
				return // the deferred cancel stops the model server
			}
			// The broken variant reads on "so that usage is counted".
			gone = true
		} else {
			sent = true
		}
		if ev.done {
			if !gone {
				rec.end = endComplete
			}
			return
		}
		if pieces > 0 {
			gap = time.AfterFunc(idle, func() { cancel(errIdle) })
		}
	}
}

// send writes one event and pushes it to the client now. The deadline covers
// this write only: a client that stops reading is cut off, while a long answer
// to a client that keeps reading is not. It never reaches past the clock for
// the whole answer, which cannot interrupt a blocked write by itself. The
// second to spare lets the gateway still say why it ended the answer.
func (g *Gateway) send(rc *http.ResponseController, w http.ResponseWriter, raw []byte, latest time.Time) error {
	limit := !g.cfg.broken(NoWriteLimit) && !g.cfg.broken(HideFlush)
	if limit {
		deadline := time.Now().Add(g.cfg.WriteTimeout)
		if latest.Before(deadline) {
			deadline = latest
		}
		if err := rc.SetWriteDeadline(deadline); err != nil {
			return err
		}
	}
	if _, err := w.Write(raw); err != nil {
		return err
	}
	// The write above only filled a buffer. Without a flush the server sends
	// nothing until 4 KiB have gathered or the handler returns.
	if err := rc.Flush(); err != nil && !g.cfg.broken(HideFlush) {
		return err
	}
	return nil
}

// withoutAddresses keeps a network error's operation and cause and drops the
// addresses, which do not belong in a log that leaves the cluster.
func withoutAddresses(err error) string {
	if op, ok := errors.AsType[*net.OpError](err); ok {
		return op.Op + ": " + op.Err.Error()
	}
	return err.Error()
}

// fail tells the client how the answer ended. Before the first byte that is a
// status code. After it, the status has gone, so it is an event in the stream,
// and there is no [DONE]: a client must treat that as a cut answer.
func (g *Gateway) fail(w http.ResponseWriter, why string, sent ...bool) {
	switch why {
	case endClientGone, endClientSlow:
		return
	}
	if len(sent) > 0 && sent[0] {
		// The last write's deadline may be the very clock that just ran out.
		_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(g.cfg.WriteTimeout))
		fmt.Fprintf(w, "data: {\"error\":{\"type\":%q}}\n\n", why)
		return
	}
	code := http.StatusBadGateway
	if why == endTTFT || why == endTotal {
		code = http.StatusGatewayTimeout
	}
	writeError(w, code, why)
}

// accessLog is ordinary logging middleware, and the usual way a stream stops
// streaming: wrapping the ResponseWriter in a struct hides Flush and the
// deadlines. Unwrap lets http.ResponseController find them again.
func (g *Gateway) accessLog(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		status := &statusWriter{ResponseWriter: w, code: http.StatusOK}
		var out http.ResponseWriter = status
		if g.cfg.broken(HideFlush) {
			out = opaque{status}
		}
		start := time.Now()
		next.ServeHTTP(out, r)
		g.log.Info("access", "path", r.URL.Path, "status", status.code, "ms", time.Since(start).Milliseconds())
	})
}

type statusWriter struct {
	http.ResponseWriter
	code int
}

func (s *statusWriter) WriteHeader(code int) {
	s.code = code
	s.ResponseWriter.WriteHeader(code)
}

func (s *statusWriter) Unwrap() http.ResponseWriter { return s.ResponseWriter }

// opaque is the broken middleware: it passes on only the three methods of
// http.ResponseWriter.
type opaque struct{ http.ResponseWriter }
