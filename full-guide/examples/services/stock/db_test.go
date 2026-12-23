package main

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/jackc/pgx/v5"
)

// These tests need a real PostgreSQL with the two roles of roles.sql:
// STOCK_ADMIN_DSN (superuser), STOCK_OWNER_DSN and STOCK_TEST_DSN (stock_app).
// STOCK_BREAK removes repairs: the test named after a repair must then fail.
type harness struct {
	t     *testing.T
	srv   *server
	url   string
	sign  func(jwt.MapClaims) string
	admin *pgx.Conn
}

func start(t *testing.T, change func(*config)) *harness {
	t.Helper()
	dsn := os.Getenv("STOCK_TEST_DSN")
	if dsn == "" {
		t.Skip("STOCK_TEST_DSN is not set")
	}
	ctx := context.Background()
	connect := func(env string) *pgx.Conn {
		c, err := pgx.Connect(ctx, os.Getenv(env))
		if err != nil {
			t.Fatalf("connect with %s failed", env)
		}
		t.Cleanup(func() { _ = c.Close(context.Background()) })
		return c
	}
	admin, owner := connect("STOCK_ADMIN_DSN"), connect("STOCK_OWNER_DSN")
	exec := func(c *pgx.Conn, sql string) {
		if _, err := c.Exec(ctx, sql); err != nil {
			t.Fatal(err)
		}
	}
	exec(admin, `DROP TABLE IF EXISTS books, orders, order_lines, idempotency_keys, carts`)
	files := []string{"schema.sql", "rls.sql"}
	if broken("no-rls") {
		files = files[:1]
	}
	for _, f := range files {
		sql, err := os.ReadFile(filepath.Join(os.Getenv("STOCK_SQL_DIR"), f))
		if err != nil {
			t.Fatal(err)
		}
		exec(owner, string(sql))
	}
	exec(admin, `INSERT INTO books (tenant, id, title, stock)
		SELECT t, n, 'book ' || n, 10 FROM unnest(ARRAY['north','south']) t, generate_series(1, 3) n`)

	cfg := defaultConfig()
	cfg.DSN = dsn
	for f := range strings.SplitSeq(os.Getenv("STOCK_BREAK"), ",") {
		if f != "" && f != "no-rls" {
			cfg.broken = append(cfg.broken, f)
		}
	}
	if change != nil {
		change(&cfg)
	}
	db, err := openPool(ctx, cfg)
	if err != nil {
		t.Fatal("pool")
	}
	t.Cleanup(db.Close)
	v, sign, _ := issuerFor(t)
	s := newServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)), db, v)
	web := httptest.NewServer(s.routes())
	t.Cleanup(web.Close)
	return &harness{t: t, srv: s, url: web.URL, sign: sign, admin: admin}
}

type answer struct {
	status   int
	body     string
	replayed bool
}

// send makes one request. It runs in other goroutines too, so it reports a
// failure instead of stopping the test.
func (h *harness) send(method, path, tenant, key, body string) answer {
	return h.sendAs(goodClaims(tenant), method, path, key, body)
}

// sendAs is send with the claims of the token chosen by the caller.
func (h *harness) sendAs(claims jwt.MapClaims, method, path, key, body string) answer {
	req, _ := http.NewRequest(method, h.url+path, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+h.sign(claims))
	if key != "" {
		req.Header.Set("Idempotency-Key", key)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		h.t.Error(err)
		return answer{}
	}
	defer func() { _ = res.Body.Close() }()
	data, _ := io.ReadAll(res.Body)
	return answer{res.StatusCode, string(data), res.Header.Get("Idempotent-Replayed") == "true"}
}

func (h *harness) order(tenant, key, body string) answer {
	return h.send("POST", "/orders", tenant, key, body)
}

const oneCopy = `{"lines":[{"book_id":1,"qty":1}]}`

func (h *harness) int(sql string) (n int) {
	h.t.Helper()
	if err := h.admin.QueryRow(context.Background(), sql).Scan(&n); err != nil {
		h.t.Fatal(err)
	}
	return n
}

func (h *harness) orders() int { return h.int(`SELECT count(*) FROM orders`) }

// beside runs two requests in a fixed order, with no guessed delay. The first
// stops at point. The second then runs until it has finished or the database
// says it is waiting for a lock. Then the first goes on.
func (h *harness) beside(point string, first, second func() answer) (answer, answer) {
	h.t.Helper()
	arrived, release := make(chan struct{}), make(chan struct{})
	var taken atomic.Bool
	h.srv.pause = func(p string) {
		if p == point && taken.CompareAndSwap(false, true) {
			close(arrived)
			<-release
		}
	}
	a, b := make(chan answer, 1), make(chan answer, 1)
	var doneA answer
	finishedA := false
	go func() { a <- first() }()
	select {
	case <-arrived:
	case doneA = <-a: // this build never reaches the point
		finishedA = true
	}
	go func() { b <- second() }()
	var doneB answer
	finishedB := false
	for deadline := time.Now().Add(10 * time.Second); !finishedB; {
		select {
		case doneB = <-b:
			finishedB = true
			continue
		case <-time.After(2 * time.Millisecond): // how often to ask, not a guess
		}
		if h.int(`SELECT count(*) FROM pg_stat_activity
			WHERE datname = current_database() AND wait_event_type = 'Lock'`) > 0 {
			break
		}
		if time.Now().After(deadline) {
			h.t.Error("the second request neither finished nor waited")
			break
		}
	}
	close(release)
	if !finishedA {
		doneA = <-a
	}
	if !finishedB {
		doneB = <-b
	}
	return doneA, doneB
}

func TestRetryAfterALostAnswerStoresOneOrder(t *testing.T) {
	h := start(t, nil)
	first := h.order("north", "k1", oneCopy)
	again := h.order("north", "k1", oneCopy)
	if first.status != 201 || again.status != 201 || again.body != first.body || !again.replayed || h.orders() != 1 {
		t.Errorf("first %v, again %v, orders stored %d; want one order and the same answer twice", first, again, h.orders())
	}
}

func TestKeyReusedForAnotherRequestIsRefused(t *testing.T) {
	h := start(t, nil)
	h.order("north", "k1", oneCopy)
	got := h.order("north", "k1", `{"lines":[{"book_id":2,"qty":1}]}`)
	if got.status != 422 || h.orders() != 1 {
		t.Errorf("got %v with %d orders, want 422 and 1", got, h.orders())
	}
}

func TestKeyReusedByAnotherCustomerIsRefused(t *testing.T) {
	h := start(t, nil)
	h.order("north", "k1", oneCopy) // as ana
	ben := goodClaims("north")
	ben["sub"] = "ben"
	got := h.sendAs(ben, "POST", "/orders", "k1", oneCopy)
	if got.status != 422 || h.orders() != 1 {
		t.Errorf("got %v with %d orders, want 422 and 1", got, h.orders())
	}
}

func TestSameKeyAtTheSameMomentStoresOneOrder(t *testing.T) {
	for _, strategy := range []string{"atomic", "serializable"} {
		t.Run(strategy, func(t *testing.T) {
			h := start(t, func(c *config) { c.Strategy = strategy })
			send := func() answer { return h.order("north", "k1", oneCopy) }
			a, b := h.beside("key", send, send)
			if h.orders() != 1 || a.status != 201 || b.status != 201 || a.body != b.body {
				t.Errorf("%d orders stored, answers %v and %v; want one order, one answer", h.orders(), a, b)
			}
		})
	}
}

func TestEachTenantHasItsOwnKeys(t *testing.T) {
	h := start(t, nil)
	a, b := h.order("north", "k1", oneCopy), h.order("south", "k1", oneCopy)
	if a.status != 201 || b.status != 201 || b.replayed || h.orders() != 2 {
		t.Errorf("answers %v %v, %d orders; want two", a, b, h.orders())
	}
}

func TestRefusedOrderLeavesNoKey(t *testing.T) {
	h := start(t, nil)
	all := `{"lines":[{"book_id":1,"qty":100}]}`
	if got := h.order("north", "k1", all); got.status != 409 {
		t.Fatalf("got %v, want 409", got)
	}
	h.int(`UPDATE books SET stock = 100 WHERE tenant = 'north' AND id = 1 RETURNING stock`)
	if got := h.order("north", "k1", all); got.status != 201 {
		t.Errorf("after restocking got %v, want 201: nothing had happened under this key", got)
	}
}

// The connection dies after the key and the order are written and before the
// commit, which is what the database sees when the process is killed.
func TestConnectionLostBeforeCommitLeavesNothing(t *testing.T) {
	h := start(t, nil)
	h.srv.pause = func(p string) {
		if p == "line" {
			h.srv.pause = func(string) {}
			h.int(`SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
				WHERE datname = current_database() AND usename = 'stock_app' AND state = 'idle in transaction'`)
		}
	}
	if got := h.order("north", "k1", oneCopy); got.status != 500 && got.status != 503 {
		t.Errorf("got %v, want a retryable error", got)
	}
	if h.orders() != 0 || h.int(`SELECT count(*) FROM idempotency_keys`) != 0 {
		t.Error("something of the dead transaction is left")
	}
	if got := h.order("north", "k1", oneCopy); got.status != 201 || h.orders() != 1 {
		t.Errorf("retry: %v with %d orders", got, h.orders())
	}
}

func TestTwoBuyersOneCopy(t *testing.T) {
	for _, strategy := range strategies {
		t.Run(strategy, func(t *testing.T) {
			h := start(t, func(c *config) { c.Strategy = strategy })
			h.int(`UPDATE books SET stock = 1 WHERE tenant = 'north' AND id = 1 RETURNING stock`)
			a, b := h.beside("stock",
				func() answer { return h.order("north", "ana", oneCopy) },
				func() answer { return h.order("north", "ben", oneCopy) })
			sold := h.int(`SELECT coalesce(sum(qty), 0)::int FROM order_lines`)
			if sold != 1 || a.status+b.status != 201+409 {
				t.Errorf("sold %d copies of a book with 1 in stock; answers %d and %d", sold, a.status, b.status)
			}
		})
	}
}

func TestOppositeOrdersDoNotDeadlock(t *testing.T) {
	h := start(t, nil)
	a, b := h.beside("line",
		func() answer {
			return h.order("north", "ana", `{"lines":[{"book_id":1,"qty":1},{"book_id":2,"qty":1}]}`)
		},
		func() answer {
			return h.order("north", "ben", `{"lines":[{"book_id":2,"qty":1},{"book_id":1,"qty":1}]}`)
		})
	if n := h.srv.deadlocks.Load(); n != 0 || a.status != 201 || b.status != 201 {
		t.Errorf("deadlocks %d, answers %d and %d; want none, 201, 201", n, a.status, b.status)
	}
}

func TestSideEffectHappensOncePerOrder(t *testing.T) {
	h := start(t, func(c *config) { c.Strategy = "serializable" })
	h.beside("stock",
		func() answer { return h.order("north", "ana", oneCopy) },
		func() answer { return h.order("north", "ben", oneCopy) })
	if h.srv.serialization.Load() == 0 {
		t.Fatal("nothing was retried, so this test proved nothing")
	}
	if n, c := h.srv.notified.Load(), h.srv.committed.Load(); n != c {
		t.Errorf("%d notifications for %d orders", n, c)
	}
}

func TestOneOpenCartPerCustomer(t *testing.T) {
	h := start(t, nil)
	a := h.send("POST", "/carts", "north", "", "")
	b := h.send("POST", "/carts", "north", "", "")
	if a.status != 201 || b.status != 409 {
		t.Errorf("got %d then %d, want 201 then 409", a.status, b.status)
	}
}

func TestPagesDoNotRepeatOrSkip(t *testing.T) {
	h := start(t, nil)
	for _, k := range []string{"a", "b", "c", "d", "e"} {
		h.order("north", k, oneCopy)
	}
	// One time for all rows, so that only the id can put them in order.
	h.int(`WITH u AS (UPDATE orders SET created_at = now() RETURNING 1) SELECT count(*) FROM u`)
	p, err := h.srv.page(context.Background(), "north", cursor{Created: time.UnixMicro(maxMicro), ID: 1<<63 - 1}, 2)
	seen, rows := map[int64]bool{}, 0
	for {
		if err != nil {
			t.Fatal(err)
		}
		for _, o := range p.Orders {
			seen[o.ID] = true
			rows++
		}
		if p.Next == "" || rows > 5 { // a page that repeats rows may not end
			break
		}
		c, derr := decodeCursor(p.Next)
		if derr != nil {
			t.Fatal(derr)
		}
		p, err = h.srv.page(context.Background(), "north", c, 2)
	}
	if len(seen) != 5 || rows != 5 {
		t.Errorf("saw %d of 5 orders in %d rows", len(seen), rows)
	}
	if got := h.send("GET", "/orders?cursor=nonsense", "north", "", ""); got.status != 400 {
		t.Errorf("bad cursor: %v", got)
	}
}

// The policy is switched off here, so that only the query's own filter is left.
func TestListQueryFiltersByTenant(t *testing.T) {
	h := start(t, nil)
	h.order("south", "k1", oneCopy)
	if _, err := h.admin.Exec(context.Background(), `ALTER TABLE orders DISABLE ROW LEVEL SECURITY`); err != nil {
		t.Fatal(err)
	}
	if got := h.send("GET", "/orders", "north", "", ""); !strings.Contains(got.body, `"orders":[]`) {
		t.Errorf("north sees another tenant's orders: %s", got.body)
	}
}

// And here the query has no filter, so only the policy is left.
func TestPolicyStopsAnUnfilteredQuery(t *testing.T) {
	h := start(t, func(c *config) { c.broken = append(c.broken, "no-tenant-filter") })
	h.order("south", "k1", oneCopy)
	if got := h.send("GET", "/orders", "north", "", ""); !strings.Contains(got.body, `"orders":[]`) {
		t.Errorf("north sees another tenant's orders: %s", got.body)
	}
}

func TestTenantDoesNotOutliveTheTransaction(t *testing.T) {
	h := start(t, func(c *config) { c.PoolSize = 1 })
	h.order("north", "k1", oneCopy)
	var left string
	if err := h.srv.db.QueryRow(context.Background(),
		`SELECT coalesce(current_setting('app.tenant', true), '')`).Scan(&left); err != nil {
		t.Fatal(err)
	}
	if left != "" {
		t.Errorf("the pooled connection still belongs to tenant %q", left)
	}
}
