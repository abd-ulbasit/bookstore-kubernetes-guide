// Added to a copy of examples/services/orders when the gauntlet's app pack
// builds its image; the chapter's program is not changed. Before an order is
// stored it looks up how many copies of the book went out in the last minute,
// and it reserves them with a call to the stock service whose settings are read
// from the environment.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/rand/v2"
	"net/http"
	_ "net/http/pprof" // served on DEBUG_ADDR only
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
)

var (
	errStockRefused = errors.New("stock service refused the reservation")
	errBookLimit    = errors.New("too many copies of one book in a minute")
)

// Far above what the lab's load orders, so that no order is refused for it.
const bookLimitPerMinute = 1_000_000

// gauntletStore is pgStore with a stock reservation around the insert.
type gauntletStore struct {
	*pgStore
	log    *slog.Logger
	client *http.Client
	url    string
	// TX_SCOPE: "insert" reserves first and then writes; "order" keeps one
	// transaction open from the insert until the reservation has answered.
	wholeOrder bool
	attempts   int
	tryTimeout time.Duration
	budget     *retryBudget // nil = retries are not limited
	// STOCK_HEDGE_AFTER: ask a second time if the first call has not answered
	// by then. 0 = one call at a time.
	hedgeAfter time.Duration
	// STOCK_MAX_CALLS: places for calls to stock that are under way.
	slots chan struct{}

	reservations prometheus.Counter
	calls        *prometheus.CounterVec
	callTime     prometheus.Histogram
}

// retryBudget lets retries happen only while they stay under ratio times the
// number of first tries, with at most ten saved up.
type retryBudget struct {
	mu     sync.Mutex
	ratio  float64
	tokens float64
}

func (b *retryBudget) deposit() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.tokens = min(10, b.tokens+b.ratio)
}

func (b *retryBudget) take() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

func appInstall(s *server, db *pgStore, log *slog.Logger) {
	g := &gauntletStore{
		pgStore: db, log: log, url: os.Getenv("STOCK_URL"),
		wholeOrder: os.Getenv("TX_SCOPE") == "order",
		attempts:   2, tryTimeout: 800 * time.Millisecond,
		reservations: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "stock_reservations_total", Help: "Orders that needed a stock reservation."}),
		calls: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "stock_calls_total", Help: "Calls made to the stock service."}, []string{"result"}),
		callTime: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name: "stock_call_duration_seconds", Help: "Time of one call to the stock service.",
			Buckets: prometheus.DefBuckets}),
	}
	if n, err := strconv.Atoi(os.Getenv("STOCK_ATTEMPTS")); err == nil && n > 0 {
		g.attempts = n
	}
	if d, err := time.ParseDuration(os.Getenv("STOCK_TRY_TIMEOUT")); err == nil && d > 0 {
		g.tryTimeout = d
	}
	if r, err := strconv.ParseFloat(os.Getenv("STOCK_RETRY_BUDGET"), 64); err == nil {
		g.budget = &retryBudget{ratio: r}
	}
	if d, err := time.ParseDuration(os.Getenv("STOCK_HEDGE_AFTER")); err == nil && d > 0 {
		g.hedgeAfter = d
	}
	maxCalls := 64
	if n, err := strconv.Atoi(os.Getenv("STOCK_MAX_CALLS")); err == nil && n > 0 {
		maxCalls = n
	}
	g.slots = make(chan struct{}, maxCalls)
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.MaxIdleConnsPerHost = 100
	if file := os.Getenv("STOCK_CA"); file != "" {
		pem, err := os.ReadFile(file)
		pool := x509.NewCertPool()
		if err != nil || !pool.AppendCertsFromPEM(pem) {
			log.Error("STOCK_CA holds no certificate; calls to stock will not verify")
		}
		transport.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS13, RootCAs: pool}
	}
	g.client = &http.Client{Transport: transport}

	stat := func(name, help string, read func(*pgxpool.Stat) float64) prometheus.Collector {
		return prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: name, Help: help},
			func() float64 { return read(db.pool.Stat()) })
	}
	s.registry.MustRegister(g.reservations, g.calls, g.callTime,
		stat("db_pool_max_conns", "Size of the database pool.",
			func(st *pgxpool.Stat) float64 { return float64(st.MaxConns()) }),
		stat("db_pool_acquired_conns", "Pool connections in use now.",
			func(st *pgxpool.Stat) float64 { return float64(st.AcquiredConns()) }),
		stat("db_pool_empty_acquires", "Acquires so far that found no idle connection.",
			func(st *pgxpool.Stat) float64 { return float64(st.EmptyAcquireCount()) }),
		stat("db_pool_canceled_acquires", "Acquires so far that gave up waiting.",
			func(st *pgxpool.Stat) float64 { return float64(st.CanceledAcquireCount()) }),
	)
	s.db = g
	if addr := os.Getenv("DEBUG_ADDR"); addr != "" {
		go func() { // ends with the process; the profiles are on the default mux
			srv := &http.Server{Addr: addr, ReadHeaderTimeout: 5 * time.Second}
			log.Warn("debug listener stopped", "error", srv.ListenAndServe().Error())
		}()
	}
}

func (g *gauntletStore) InsertOrder(ctx context.Context, o orderRequest) (id int64, err error) {
	if err := g.checkBookLimit(ctx, o); err != nil {
		return 0, err
	}
	if !g.wholeOrder {
		if err := g.reserve(ctx, o); err != nil {
			return 0, err
		}
		return g.pgStore.InsertOrder(ctx, o)
	}
	// One transaction, so that a refused reservation leaves no row behind.
	err = g.do(ctx, "INSERT orders", func(qctx context.Context, c *pgxpool.Conn) error {
		tx, err := c.Begin(qctx)
		if err != nil {
			return err
		}
		defer func() { _ = tx.Rollback(context.WithoutCancel(ctx)) }()
		if err := tx.QueryRow(qctx,
			`INSERT INTO orders (book_id, qty) VALUES ($1, $2) RETURNING id`,
			o.BookID, o.Qty).Scan(&id); err != nil {
			return err
		}
		if err := g.reserve(ctx, o); err != nil {
			return err
		}
		return tx.Commit(ctx)
	})
	return id, err
}

// checkBookLimit reads the copies of the book ordered in the last minute.
func (g *gauntletStore) checkBookLimit(ctx context.Context, o orderRequest) error {
	return g.do(ctx, "SELECT orders", func(qctx context.Context, c *pgxpool.Conn) error {
		var sold int64
		if err := c.QueryRow(qctx,
			`SELECT coalesce(sum(qty), 0) FROM orders WHERE book_id = $1 AND created_at > now() - interval '1 minute'`,
			o.BookID).Scan(&sold); err != nil {
			return err
		}
		if sold+int64(o.Qty) > bookLimitPerMinute {
			return errBookLimit
		}
		return nil
	})
}

// reserve asks the stock service, up to g.attempts times.
func (g *gauntletStore) reserve(ctx context.Context, o orderRequest) error {
	g.reservations.Inc()
	if g.budget != nil {
		g.budget.deposit()
	}
	body, _ := json.Marshal(o)
	var err error
	for try := 1; try <= g.attempts; try++ {
		if try > 1 {
			if g.budget != nil && !g.budget.take() {
				break
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(rand.N(10 * time.Millisecond)):
			}
		}
		if err = g.try(ctx, body); err == nil {
			return nil
		}
		// The text of a transport error names the URL and the reason, and
		// holds no secret and nothing the caller sent.
		g.log.WarnContext(ctx, "stock call failed", "try", try, "error", err.Error())
		if ctx.Err() != nil {
			break
		}
	}
	return fmt.Errorf("reserve: %w", err)
}

// try is one attempt at a reservation: one call, or two if hedging is on and
// the first is slow, and then the answer that comes first.
func (g *gauntletStore) try(ctx context.Context, body []byte) error {
	ctx, cancel := context.WithTimeout(ctx, g.tryTimeout)
	defer cancel()
	if g.hedgeAfter <= 0 {
		if err := g.takeSlot(ctx); err != nil {
			return err
		}
		defer g.freeSlot()
		return g.call(ctx, body)
	}
	answers := make(chan error)
	ask := func() {
		if err := g.takeSlot(ctx); err != nil {
			answers <- err
			return
		}
		defer g.freeSlot()
		answers <- g.call(ctx, body)
	}
	go ask()
	select {
	case err := <-answers:
		return err
	case <-time.After(g.hedgeAfter):
	}
	go ask()
	return <-answers
}

func (g *gauntletStore) takeSlot(ctx context.Context) error {
	select {
	case g.slots <- struct{}{}:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("waiting to call stock: %w", ctx.Err())
	}
}

func (g *gauntletStore) freeSlot() { <-g.slots }

func (g *gauntletStore) call(ctx context.Context, body []byte) (err error) {
	ctx, cancel := context.WithTimeout(ctx, g.tryTimeout)
	defer cancel()
	start := time.Now()
	defer func() {
		g.callTime.Observe(time.Since(start).Seconds())
		result := "ok"
		if err != nil {
			result = errClass(err)
		}
		g.calls.WithLabelValues(result).Inc()
	}()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, g.url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := g.client.Do(req)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, resp.Body)
	if resp.StatusCode != http.StatusCreated {
		return errStockRefused
	}
	return nil
}
