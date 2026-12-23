// Command server serves the two endpoints the chapter measures.
package main

import (
	"flag"
	"log"
	"net/http"
	"net/http/pprof"
	"os"
	"runtime"
	"runtime/trace"
	"sync"
	"time"

	"github.com/bookstore-platform/faster"
)

const titles = 1000

func main() {
	addr := flag.String("addr", ":8080", "service address")
	// Profiles show source paths, arguments and memory contents, so they are
	// on their own listener, bound to loopback. Reaching it takes a process in
	// the same network namespace.
	debug := flag.String("pprof", "127.0.0.1:6060", "profiling address")
	summary := flag.String("summary", "maps", "maps or structs")
	mode := flag.String("ledger", "global", "global, narrow or sharded")
	journal := flag.String("journal", "/data/journal", "reservation journal")
	delay := flag.Duration("commit-delay", 0, "deliberate: add this to every journal sync, as a slower disk or a synchronous replica would")
	stallEvery := flag.Duration("stall-every", 0, "deliberate: stop all requests this often")
	stallFor := flag.Duration("stall-for", 500*time.Millisecond, "how long a stall lasts")
	slow := flag.Duration("flight", 0, "write one execution trace when a reservation takes longer than this")
	flag.Parse()

	builders := map[string]func(int, []faster.Order) ([]byte, error){
		"maps": faster.SummaryMaps, "structs": faster.SummaryStructs,
	}
	build, ok := builders[*summary]
	if !ok {
		log.Fatalf("unknown -summary %q", *summary)
	}
	f, err := os.OpenFile(*journal, os.O_CREATE|os.O_TRUNC|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		log.Fatal(err)
	}
	ledger, err := faster.NewLedger(faster.Mode(*mode), slowCommit{f, *delay}, titles, 1_000_000)
	if err != nil {
		log.Fatal(err)
	}

	// Record every contended lock, and sample blocking. It costs CPU: use lower
	// rates in production.
	runtime.SetMutexProfileFraction(1)
	runtime.SetBlockProfileRate(10_000) // one sample per 10 microseconds blocked

	reserve := faster.ReserveHandler(ledger, titles)
	if *slow > 0 {
		reserve = recordSlow(reserve, *slow, "/data/flight.trace")
	}
	mux := http.NewServeMux()
	mux.Handle("GET /summary", faster.SummaryHandler(faster.NewStore(1000, 200), build))
	mux.Handle("POST /reserve", reserve)
	mux.HandleFunc("GET /debug/runtime", faster.RuntimeStats)

	var handler http.Handler = mux
	if *stallEvery > 0 {
		handler = stall(mux, *stallEvery, *stallFor)
	}

	dbg := http.NewServeMux()
	dbg.HandleFunc("/debug/pprof/", pprof.Index)
	dbg.HandleFunc("/debug/pprof/profile", pprof.Profile)
	go func() {
		log.Fatal((&http.Server{Addr: *debug, Handler: dbg, ReadHeaderTimeout: 5 * time.Second}).ListenAndServe())
	}()

	srv := &http.Server{
		Addr: *addr, Handler: handler,
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second,
		WriteTimeout: 30 * time.Second, IdleTimeout: time.Minute,
	}
	log.Printf("serving on %s, summary=%s ledger=%s", *addr, *summary, *mode)
	log.Fatal(srv.ListenAndServe())
}

// slowCommit is a journal whose commits take at least delay longer. A local
// disk can answer in a fraction of a millisecond or in several, so the lab
// adds a fixed wait to get the same shape on every machine.
type slowCommit struct {
	*os.File
	delay time.Duration
}

func (s slowCommit) Sync() error {
	err := s.File.Sync()
	time.Sleep(s.delay)
	return err
}

// stall imitates a server that stops for a while at regular intervals, as a
// long pause or a blocked dependency would.
func stall(next http.Handler, every, length time.Duration) http.Handler {
	var mu sync.RWMutex
	go func() {
		for range time.Tick(every) {
			mu.Lock()
			time.Sleep(length)
			mu.Unlock()
		}
	}()
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.RLock()
		//lint:ignore SA2001 waiting for the lock is the whole point
		mu.RUnlock()
		next.ServeHTTP(w, r)
	})
}

// recordSlow keeps the last moments of the execution trace in memory and
// writes them out the first time a request is slow, after it has happened.
func recordSlow(next http.Handler, limit time.Duration, path string) http.Handler {
	fr := trace.NewFlightRecorder(trace.FlightRecorderConfig{MinAge: 200 * time.Millisecond, MaxBytes: 4 << 20})
	if err := fr.Start(); err != nil {
		log.Fatal(err)
	}
	var once sync.Once
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		next.ServeHTTP(w, r)
		if took := time.Since(start); took > limit {
			once.Do(func() {
				f, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
				if err != nil {
					log.Print(err)
					return
				}
				defer f.Close()
				if _, err := fr.WriteTo(f); err != nil {
					log.Print(err)
					return
				}
				log.Printf("a request took %v: trace written to %s", took.Round(time.Millisecond), path)
			})
		}
	})
}
