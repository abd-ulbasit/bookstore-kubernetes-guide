// Command flags runs the book search service ("serve") and the small client
// the lab measures it with ("probe").
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	books "github.com/bookstore-platform/flags"
	flagd "github.com/open-feature/go-sdk-contrib/providers/flagd/pkg"
	"github.com/open-feature/go-sdk/openfeature"
	"github.com/prometheus/client_golang/prometheus"
)

func main() {
	var err error
	switch {
	case len(os.Args) > 1 && os.Args[1] == "serve":
		err = serve()
	case len(os.Args) > 2 && os.Args[1] == "probe":
		err = probe(os.Args[2], os.Args[3:])
	default:
		err = errors.New("usage: flags serve | flags probe COMMAND")
	}
	if err != nil {
		log.Fatal(err)
	}
}

// serve reads FLAGD_RESOLVER, FLAGD_HOST and FLAGD_PORT through the provider.
// The other variables exist so the lab can show each mistake.
func serve() error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()

	log.SetFlags(log.LstdFlags | log.Lmicroseconds | log.LUTC)

	provider, err := flagd.NewProvider()
	if err != nil {
		return fmt.Errorf("flag provider: %w", err)
	}
	logFlagEvents()
	if os.Getenv("STARTUP") == "wait" {
		// The deliberate mistake of step 4: no flags, no service.
		err = openfeature.SetProviderAndWait(provider)
	} else {
		// Start now and take the flags when they arrive. Until then every
		// flag has its code default.
		err = openfeature.SetProvider(provider)
	}
	if err != nil {
		return fmt.Errorf("flag provider: %w", err)
	}
	defer openfeature.Shutdown()

	reg := prometheus.NewRegistry()
	client := openfeature.NewClient("books")
	client.AddHooks(books.NewEvaluationMetrics(reg))

	work, _ := time.ParseDuration(os.Getenv("WORK")) // unset means no delay
	s := books.NewServer(books.NewFlags(client, os.Getenv("KILL_SWITCH_DEFAULT") != "false"), reg,
		books.Options{ReadTwice: os.Getenv("READ_FLAG_TWICE") == "true", Work: work})
	srv := &http.Server{Addr: ":8080", Handler: s.Handler(reg), ReadHeaderTimeout: 5 * time.Second}
	// ListenAndServe returns as soon as Shutdown starts, so wait for the
	// requests in flight before the process exits.
	drained := make(chan struct{})
	go func() {
		defer close(drained)
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdown)
	}()
	log.Print("listening on :8080")
	if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	<-drained
	return nil
}

// logFlagEvents records when the provider's flags arrive, change or go stale.
func logFlagEvents() {
	for _, t := range []openfeature.EventType{openfeature.ProviderReady,
		openfeature.ProviderConfigChange, openfeature.ProviderStale, openfeature.ProviderError} {
		callback := func(d openfeature.EventDetails) {
			log.Printf("flags: %s %s %v", t, d.Message, d.FlagChanges)
		}
		openfeature.AddHandler(t, &callback)
	}
}
