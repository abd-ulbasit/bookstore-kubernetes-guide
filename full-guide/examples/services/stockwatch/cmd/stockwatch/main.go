// Command stockwatch serves the stock watch. A built-in feed stands in for the
// warehouse, which would otherwise be a message queue.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"math/rand/v2"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"sync"
	"syscall"
	"time"

	"github.com/bookstore/services/stockwatch"
)

func main() {
	log.SetFlags(log.Lmicroseconds)
	if err := run(); err != nil {
		log.Fatal(err)
	}
}

func run() error {
	var (
		listen    = flag.String("listen", "127.0.0.1:7443", "API address (TLS)")
		health    = flag.String("health", "127.0.0.1:7444", "health check address (plain text)")
		certDir   = flag.String("certs", "certs", "directory with server.crt, server.key and ca.crt")
		serverAs  = flag.String("cert-name", "server", "name of the server's certificate and key in -certs")
		policy    = flag.String("policy", "policy.json", "who may do what")
		clientTLS = flag.String("client-auth", "require", "require, or none to verify the server only")
		logFile   = flag.String("log", "", "change log; without it changes are lost on restart")
		slow      = flag.String("slow", "latest", "lockstep, unbounded, latest or end")
		queue     = flag.Int("queue", 256, "with -slow=end, the most changes that may wait for one stream")
		history   = flag.Int("history", 10_000, "changes kept for clients that resume")
		books     = flag.Int("books", 5, "number of books; nobody has counted the last one")
		feed      = flag.Int("feed", 2, "stock changes per second")
		feedMax   = flag.Uint64("feed-max", 0, "stop the feed at this change number; 0 is never")
		age       = flag.Duration("max-stream-age", time.Minute, "longest life of a stream; a connection gets this long again as grace; 0 is for ever")
		drain     = flag.Bool("drain", true, "end open streams on shutdown")
		stopWait  = flag.Duration("stop-timeout", 10*time.Second, "longest wait for calls on shutdown; 0 is for ever")
		pingMin   = flag.Duration("ping-min-time", 5*time.Minute, "shortest keepalive ping interval a client may use")
		reflect   = flag.Bool("reflection", false, "serve the reflection service")
		reload    = flag.Duration("reload", 2*time.Second, "how often to read the certificates again")
		stats     = flag.Duration("stats", 0, "print counters this often")
	)
	flag.Parse()

	store, err := stockwatch.Open(stockwatch.Options{
		Policy: stockwatch.SlowPolicy(*slow), Queue: *queue, History: *history, LogFile: *logFile,
	})
	if err != nil {
		return err
	}
	defer store.Close()
	counted := max(*books-1, 1)
	if err := seed(store, *books); err != nil {
		return err
	}

	file := func(n string) string { return filepath.Join(*certDir, n) }
	ca := file("ca.crt")
	var rules stockwatch.Policy
	switch *clientTLS {
	case "require":
		if rules, err = stockwatch.LoadPolicy(*policy); err != nil {
			return err
		}
	case "none":
		ca = "" // anyone who can reach the port can read
	default:
		return errors.New("-client-auth must be require or none")
	}
	certs, err := stockwatch.LoadServerCerts(file(*serverAs+".crt"), file(*serverAs+".key"), ca)
	if err != nil {
		return err
	}
	api, err := net.Listen("tcp", *listen)
	if err != nil {
		return err
	}
	probes, err := net.Listen("tcp", *health)
	if err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	// Every goroutine started here is waited for before run returns.
	var wg sync.WaitGroup
	defer wg.Wait()
	defer stop()
	wg.Go(func() { every(ctx, *reload, func() { reloadCerts(certs) }) })
	if *stats > 0 {
		wg.Go(func() { every(ctx, *stats, func() { printStats(store) }) })
	}
	if *feed > 0 {
		wg.Go(func() { runFeed(ctx, store, counted, *feed, *feedMax) })
	}
	wg.Go(func() {
		<-ctx.Done()
		log.Print("shutting down")
	})
	log.Printf("listening on %s, slow=%s, client-auth=%s", *listen, *slow, *clientTLS)
	err = stockwatch.Serve(ctx, api, probes, store, stockwatch.ServerOptions{
		Certs: certs, Policy: rules, MaxStreamAge: *age, Reflection: *reflect,
		PingMinTime: *pingMin, Drain: *drain, StopTimeout: *stopWait,
	})
	log.Print("stopped")
	return err
}

func bookID(i int) string { return fmt.Sprintf("book-%03d", i) }

// seed gives every book that the log does not know a first level.
func seed(store *stockwatch.Store, books int) error {
	for i := 1; i <= books; i++ {
		if _, ok := store.Get(bookID(i)); ok {
			continue
		}
		var quantity *int32
		if i < books {
			n := int32(20 + i)
			quantity = &n
		}
		if err := store.Apply(bookID(i), quantity); err != nil {
			return err
		}
	}
	return nil
}

// runFeed changes one book at a time. It works in ticks of 10 ms, because a
// timer cannot fire thousands of times a second reliably.
func runFeed(ctx context.Context, store *stockwatch.Store, books, perSecond int, last uint64) {
	const tick = 10 * time.Millisecond
	start, done := time.Now(), 0
	every(ctx, tick, func() {
		for due := int(time.Since(start).Seconds() * float64(perSecond)); done < due; done++ {
			if changes, _, _ := store.Stats(); (last > 0 && changes >= last) || ctx.Err() != nil {
				return
			}
			n := rand.Int32N(50)
			if err := store.Apply(bookID(1+rand.IntN(books)), &n); err != nil {
				log.Printf("feed: %v", err)
			}
		}
	})
}

func every(ctx context.Context, d time.Duration, f func()) {
	t := time.NewTicker(d)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			f()
		}
	}
}

func reloadCerts(certs *stockwatch.ServerCerts) {
	if err := certs.Reload(); err != nil {
		log.Printf("keeping the old certificate: %v", err)
	}
}

func printStats(store *stockwatch.Store) {
	runtime.GC() // so that the heap figure is what is still in use
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	changes, subscribers, queued := store.Stats()
	fmt.Fprintf(os.Stderr, "stats changes=%d subscribers=%d queued=%d heap_kib=%d goroutines=%d\n",
		changes, subscribers, queued, m.HeapAlloc/1024, runtime.NumGoroutine())
}
