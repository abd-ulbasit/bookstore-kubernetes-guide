package gateway

import (
	"context"
	"log/slog"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"
)

// Why a request ended. A fixed set, because it is a metric label.
const (
	endComplete   = "complete"
	endClientGone = "client_gone"
	endClientSlow = "client_slow"
	endTTFT       = "first_token_timeout"
	endIdle       = "idle_timeout"
	endTotal      = "total_timeout"
	endUpstream   = "upstream_error"
)

// record is the one account of a request. It has counts and times, and no
// prompt or answer: logs and traces are read by more people than the data is.
type record struct {
	tenant, model, backend, end string

	tokensIn, tokensOut int
	estimated           bool // no usage report arrived, so these are guesses
	queued, ttft, total time.Duration
}

// Metrics are the gateway's Prometheus series. Every label value comes from the
// key file, the model list or the constants above, never from a request.
type Metrics struct {
	requests, tokens, refused *prometheus.CounterVec
	inflight                  prometheus.Gauge
	orphaned                  prometheus.Counter
	queue, ttft               *prometheus.HistogramVec
}

// NewMetrics registers the series with r.
func NewMetrics(r prometheus.Registerer) *Metrics {
	m := &Metrics{
		requests: prometheus.NewCounterVec(prometheus.CounterOpts{Name: "gateway_requests_total"}, []string{"tenant", "model", "end"}),
		tokens:   prometheus.NewCounterVec(prometheus.CounterOpts{Name: "gateway_tokens_total"}, []string{"tenant", "model", "direction"}),
		refused:  prometheus.NewCounterVec(prometheus.CounterOpts{Name: "gateway_refused_total"}, []string{"tenant", "code"}),
		inflight: prometheus.NewGauge(prometheus.GaugeOpts{Name: "gateway_inflight_requests"}),
		orphaned: prometheus.NewCounter(prometheus.CounterOpts{Name: "gateway_orphaned_pieces_total", Help: "Pieces of text read from a model server after the client had gone."}),
		queue:    prometheus.NewHistogramVec(prometheus.HistogramOpts{Name: "gateway_queue_wait_seconds", Buckets: prometheus.ExponentialBuckets(0.01, 2, 14)}, []string{"tenant"}),
		ttft:     prometheus.NewHistogramVec(prometheus.HistogramOpts{Name: "gateway_first_token_seconds", Buckets: prometheus.ExponentialBuckets(0.05, 2, 12)}, []string{"model"}),
	}
	r.MustRegister(m.requests, m.tokens, m.refused, m.inflight, m.orphaned, m.queue, m.ttft)
	return m
}

// report writes the metrics, the log line and the end of the span.
func (g *Gateway) report(ctx context.Context, span trace.Span, r record) {
	m := g.metrics
	m.requests.WithLabelValues(r.tenant, r.model, r.end).Inc()
	m.tokens.WithLabelValues(r.tenant, r.model, "input").Add(float64(r.tokensIn))
	m.tokens.WithLabelValues(r.tenant, r.model, "output").Add(float64(r.tokensOut))
	if r.ttft > 0 {
		m.ttft.WithLabelValues(r.model).Observe(r.ttft.Seconds())
	}
	g.log.LogAttrs(ctx, slog.LevelInfo, "usage",
		slog.String("tenant", r.tenant), slog.String("model", r.model), slog.String("backend", r.backend),
		slog.Int("tokens_in", r.tokensIn), slog.Int("tokens_out", r.tokensOut), slog.Bool("estimated", r.estimated),
		slog.Int64("queued_ms", r.queued.Milliseconds()), slog.Int64("first_token_ms", r.ttft.Milliseconds()),
		slog.Int64("total_ms", r.total.Milliseconds()), slog.String("end", r.end),
		slog.String("trace_id", span.SpanContext().TraceID().String()))
	// The gen_ai.* names are from the OpenTelemetry GenAI conventions, which
	// are still in Development: expect them to change.
	span.SetAttributes(
		attribute.String("gen_ai.operation.name", "chat"),
		attribute.String("gen_ai.provider.name", "vllm"),
		attribute.String("gen_ai.request.model", r.model),
		attribute.Int("gen_ai.usage.input_tokens", r.tokensIn),
		attribute.Int("gen_ai.usage.output_tokens", r.tokensOut),
		attribute.String("gateway.tenant", r.tenant),
		attribute.String("gateway.end", r.end))
	if r.ttft > 0 { // without a first token there is no time to report
		span.SetAttributes(attribute.Float64("gen_ai.response.time_to_first_chunk", r.ttft.Seconds()))
	}
	if r.end != endComplete && r.end != endClientGone {
		span.SetStatus(codes.Error, r.end)
	}
	span.End()
}
