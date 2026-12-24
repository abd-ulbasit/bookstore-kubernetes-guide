// Command gateway runs the LLM gateway inside a cluster.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"go.opentelemetry.io/otel/exporters/stdout/stdouttrace"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"

	"bookstore.example/llm-gateway/internal/gateway"
)

// sendBuffer bounds what the kernel holds for one client. Left alone, Linux can
// grow it to megabytes, which hides a client that has stopped reading until the
// whole answer is already in memory.
const sendBuffer = 32 << 10

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(log); err != nil {
		log.Error("stopped", "error", err)
		os.Exit(1)
	}
}

// config reads the defaults, then the environment. A value that does not parse
// stops the program: a limit must never silently fall back to its default.
func config() (gateway.Config, error) {
	c := gateway.Defaults()
	var errs []error
	number := func(name string, to *int) {
		if v := os.Getenv(name); v != "" {
			n, err := strconv.Atoi(v)
			if err != nil || n < 1 {
				errs = append(errs, fmt.Errorf("%s: %q is not a positive number", name, v))
				return
			}
			*to = n
		}
	}
	duration := func(name string, to *time.Duration) {
		if v := os.Getenv(name); v != "" {
			d, err := time.ParseDuration(v)
			if err != nil || d <= 0 {
				errs = append(errs, fmt.Errorf("%s: %q is not a positive duration", name, v))
				return
			}
			*to = d
		}
	}
	number("SLOTS", &c.Slots)
	number("QUEUE_LEN", &c.QueueLen)
	number("MAX_WAITING", &c.MaxWaiting)
	number("MAX_TOKENS", &c.MaxTokens)
	number("BUDGET", &c.Budget)
	duration("QUEUE_WAIT", &c.QueueWait)
	duration("BUDGET_WINDOW", &c.BudgetWindow)
	duration("TTFT_TIMEOUT", &c.TTFT)
	duration("IDLE_TIMEOUT", &c.Idle)
	duration("TOTAL_TIMEOUT", &c.Total)
	duration("WRITE_TIMEOUT", &c.WriteTimeout)
	if v := os.Getenv("MODELS"); v != "" {
		c.Models = strings.Split(v, ",")
	}
	c.Broken = os.Getenv("BROKEN")
	return c, errors.Join(errs...)
}

func run(log *slog.Logger) error {
	cfg, err := config()
	if err != nil {
		return err
	}
	data, err := os.ReadFile(os.Getenv("KEYS_FILE"))
	if err != nil {
		return err
	}
	keys, err := gateway.ParseKeys(data)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()

	restConfig, err := rest.InClusterConfig()
	if err != nil {
		return err
	}
	client, err := kubernetes.NewForConfig(restConfig)
	if err != nil {
		return err
	}
	endpoints := gateway.NewEndpoints()
	syncCtx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	// Watch runs until ctx ends; only the wait for the first list is bounded.
	synced := make(chan error, 1)
	go func() {
		synced <- endpoints.Watch(ctx, client, os.Getenv("MODEL_NAMESPACE"), os.Getenv("MODEL_SERVICE"))
	}()
	select {
	case err := <-synced:
		if err != nil {
			return err
		}
	case <-syncCtx.Done():
		return errors.New("no endpoint list after a minute: check RBAC and the NetworkPolicy")
	}

	// The exporter prints spans to stdout so that the lab can read one. In a
	// real deployment this is the OTLP exporter.
	exporter, err := stdouttrace.New()
	if err != nil {
		return err
	}
	traces := sdktrace.NewTracerProvider(sdktrace.WithBatcher(exporter))
	defer func() { _ = traces.Shutdown(context.Background()) }()

	registry := prometheus.NewRegistry()
	upstream := &http.Transport{ // no proxy from the environment, and no total timeout
		DialContext:         (&net.Dialer{Timeout: 2 * time.Second}).DialContext,
		MaxIdleConnsPerHost: cfg.Slots,
		IdleConnTimeout:     30 * time.Second,
		ReadBufferSize:      4 << 10,
	}
	gw := gateway.New(cfg, keys, endpoints, upstream, gateway.NewMetrics(registry), log, traces.Tracer("llm-gateway"))

	public := &http.Server{
		Addr:    ":8080",
		Handler: gw.Handler(),
		// No WriteTimeout: it would cut every long answer. The gateway sets a
		// deadline on each write instead.
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		IdleTimeout:       60 * time.Second,
		ConnState: func(c net.Conn, s http.ConnState) {
			if tcp, ok := c.(*net.TCPConn); ok && s == http.StateNew {
				_ = tcp.SetWriteBuffer(sendBuffer)
			}
		},
	}
	admin := http.NewServeMux()
	admin.Handle("GET /metrics", promhttp.HandlerFor(registry, promhttp.HandlerOpts{}))
	admin.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprintln(w, "ok") })
	private := &http.Server{Addr: ":9090", Handler: admin, ReadHeaderTimeout: 5 * time.Second}

	failed := make(chan error, 2)
	go func() { failed <- public.ListenAndServe() }()
	go func() { failed <- private.ListenAndServe() }()
	log.Info("listening", "slots", cfg.Slots, "broken", cfg.Broken)
	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	// Streams in flight get the grace period to finish.
	drain, done := context.WithTimeout(context.Background(), 25*time.Second)
	defer done()
	return errors.Join(public.Shutdown(drain), private.Shutdown(drain))
}
