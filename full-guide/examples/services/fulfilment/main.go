// Command fulfilment is one bookstore order process in two forms, a plain
// service and a Temporal workflow, plus the fake provider and the driver the
// lab measures them with.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	tlog "go.temporal.io/sdk/log"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"

	"github.com/bookstore-platform/fulfilment/broken"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: fulfilment worker|naive|provider|drive|get|idle [flags]")
		os.Exit(2)
	}
	if err := run(ctx, os.Args[1], os.Args[2:]); err != nil {
		fmt.Fprintln(os.Stderr, "fulfilment:", err)
		os.Exit(1)
	}
}

type config struct {
	address, namespace, queue, providerURL, naiveURL, codecKey string
}

func run(ctx context.Context, cmd string, args []string) error {
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	var c config
	fs.StringVar(&c.address, "address", env("TEMPORAL_ADDRESS", "temporal:7233"), "Temporal frontend")
	fs.StringVar(&c.namespace, "namespace", env("TEMPORAL_NAMESPACE", "bookstore"), "Temporal namespace")
	fs.StringVar(&c.queue, "task-queue", taskQueue, "task queue")
	fs.StringVar(&c.providerURL, "provider", env("PROVIDER_URL", "http://provider:8080"), "fake provider")
	fs.StringVar(&c.naiveURL, "naive", env("NAIVE_URL", "http://naive:8080"), "the service without an engine")
	fs.StringVar(&c.codecKey, "codec-key", os.Getenv("CODEC_KEY_FILE"), "32 byte key file; empty stores payloads as JSON")

	switch cmd {
	case "idle":
		// Keeps a Pod of this shell-less image alive, to exec into.
		<-ctx.Done()
		return nil
	case "provider":
		latency := fs.Duration("latency", 300*time.Millisecond, "time before every answer")
		if err := fs.Parse(args); err != nil {
			return err
		}
		return serve(ctx, newProvider(*latency, 30*time.Second).handler())
	case "naive":
		if err := fs.Parse(args); err != nil {
			return err
		}
		n := &naive{a: activities(c.providerURL, false), waiting: map[string]chan struct{}{}}
		return serve(ctx, n.handler(ctx))
	case "worker":
		release := fs.String("release", env("RELEASE", V1), "which workflow code to run")
		buildID := fs.String("build-id", os.Getenv("BUILD_ID"), "turns Worker Versioning on, with this build ID")
		noKey := fs.Bool("no-charge-key", os.Getenv("NO_CHARGE_KEY") == "true", "BROKEN: charge without an idempotency key")
		if err := fs.Parse(args); err != nil {
			return err
		}
		return runWorker(ctx, c, *release, *buildID, activities(c.providerURL, *noKey))
	case "drive":
		var d drive
		fs.StringVar(&d.mode, "mode", "temporal", "temporal or naive")
		fs.IntVar(&d.n, "n", 1, "orders")
		fs.StringVar(&d.prefix, "prefix", "order", "order ID prefix")
		fs.DurationVar(&d.every, "every", 500*time.Millisecond, "pause between orders")
		fs.DurationVar(&d.shipAfter, "ship-after", 3*time.Second, "when the warehouse reports shipped; negative is never")
		fs.BoolVar(&d.shipOnly, "ship-only", false, "start nothing, only report shipped")
		fs.StringVar(&d.order.Card, "card", cardOK, "card behaviour")
		fs.StringVar(&d.order.Customer, "customer", "Ada Lovelace", "customer name")
		fs.IntVar(&d.order.BookSeconds, "book-seconds", 1, "how long booking takes")
		fs.BoolVar(&d.order.NoHeartbeat, "no-heartbeat", false, "book without a heartbeat")
		fs.DurationVar(&d.order.ShipWithin, "ship-within", 0, "refund if not shipped in this time (default 72h)")
		if err := fs.Parse(args); err != nil {
			return err
		}
		return d.run(ctx, c)
	case "get":
		// get /summary, /calls/ID, and POST for /repair.
		method := fs.String("method", http.MethodGet, "HTTP method")
		if err := fs.Parse(args); err != nil {
			return err
		}
		return get(ctx, *method, c.providerURL+fs.Arg(0), os.Stdout)
	}
	return fmt.Errorf("unknown command %q", cmd)
}

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func activities(providerURL string, noKey bool) *Activities {
	return &Activities{Provider: providerURL, HTTP: &http.Client{Timeout: time.Minute}, NoChargeKey: noKey}
}

func dial(c config) (client.Client, error) {
	o, err := withCodec(client.Options{
		HostPort:  c.address,
		Namespace: c.namespace,
		Logger:    tlog.NewStructuredLogger(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelWarn}))),
	}, c.codecKey)
	if err != nil {
		return nil, err
	}
	return client.Dial(o)
}

func runWorker(ctx context.Context, c config, release, buildID string, a *Activities) error {
	cl, err := dial(c)
	if err != nil {
		return err
	}
	defer cl.Close()

	// A worker asks the server for work over one outbound connection. It listens
	// on no port and needs no Kubernetes permission.
	opts := worker.Options{WorkerStopTimeout: 15 * time.Second}
	if buildID != "" {
		// Pinned: a run finishes on the build it started on, so old and new
		// workers run side by side until the old runs are done.
		opts.DeploymentOptions = worker.DeploymentOptions{
			UseVersioning:             true,
			Version:                   worker.WorkerDeploymentVersion{DeploymentName: "fulfilment", BuildID: buildID},
			DefaultVersioningBehavior: workflow.VersioningBehaviorPinned,
		}
	}
	w := worker.New(cl, c.queue, opts)
	register := workflow.RegisterOptions{Name: workflowType}
	switch release {
	case V1, V2Unpatched, V2Patched, NoDisconnect:
		w.RegisterWorkflowWithOptions(Flow{release}.Order, register)
	case "clock":
		w.RegisterWorkflowWithOptions(broken.Clock, register)
	default:
		return fmt.Errorf("unknown release %q", release)
	}
	w.RegisterActivityWithOptions(a, activity.RegisterOptions{})
	slog.Info("worker started", "release", release, "queue", c.queue, "build", buildID)

	if err := w.Start(); err != nil {
		return err
	}
	<-ctx.Done()
	// Stop takes no new task and waits for the ones in hand.
	w.Stop()
	return nil
}

func serve(ctx context.Context, h http.Handler) error {
	s := &http.Server{Addr: ":8080", Handler: h, ReadHeaderTimeout: 5 * time.Second}
	drained := make(chan struct{})
	go func() {
		defer close(drained)
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = s.Shutdown(shutdown)
	}()
	if err := s.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	// ListenAndServe returns at once; wait for the requests in hand.
	<-drained
	return nil
}

func get(ctx context.Context, method, url string, w io.Writer) error {
	req, err := http.NewRequestWithContext(ctx, method, url, nil)
	if err != nil {
		return err
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	_, err = io.Copy(w, res.Body)
	return err
}
