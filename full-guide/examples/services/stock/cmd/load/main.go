// Command load sends many orders at once, loses some answers on the way, sends
// some twice, retries, and then compares three numbers for every book: the
// stock that left, the order lines, and the answers the clients hold.
package main

import (
	"bytes"
	"context"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"log"
	"math/rand/v2"
	"net/http"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/jackc/pgx/v5"
)

type line struct {
	BookID int `json:"book_id"`
	Qty    int `json:"qty"`
}

// intent is one thing a customer wants: one key, however often it is sent.
type intent struct {
	tenant, key string
	lines       []line
	mu          sync.Mutex
	orders      map[int64]bool // the order ids this client was told
	refused     bool
}

var tenants = []string{"north", "south"}

const books = 5 // per tenant

var sent, lost, errors5xx, gaveUp atomic.Int64

func main() {
	url := flag.String("url", "http://p20-02-proxy:8081", "where to send")
	n := flag.Int("n", 4000, "orders wanted")
	workers := flag.Int("c", 32, "at a time")
	stock := flag.Int("stock", 300, "copies of each book at the start")
	keyFile := flag.String("key", "", "Ed25519 private key that signs the tokens")
	seed := flag.Uint64("seed", 1, "the same seed asks for the same books")
	flag.Parse()
	ctx := context.Background()

	// A superuser, because the audit must see every tenant.
	db, err := pgx.Connect(ctx, os.Getenv("ADMIN_DSN"))
	if err != nil {
		log.Fatal("cannot reach the database")
	}
	reset(ctx, db, *stock)

	tokens := sign(*keyFile)
	rng := rand.New(rand.NewPCG(*seed, 2))
	run := time.Now().UnixNano()
	intents := make([]*intent, *n)
	for i := range intents {
		in := &intent{tenant: tenants[rng.IntN(len(tenants))],
			key: fmt.Sprintf("load-%d-%d", run, i), orders: map[int64]bool{}}
		first := 1 + rng.IntN(books)
		in.lines = []line{{first, 1}}
		if i%3 == 0 { // two books, in either order
			in.lines = append(in.lines, line{1 + (first+rng.IntN(books-1))%books, 1})
		}
		intents[i] = in
	}

	// Keep-alive off: see cmd/proxy. Every retry here is one we can count.
	client := &http.Client{Timeout: 10 * time.Second,
		Transport: &http.Transport{DisableKeepAlives: true}}
	queue := make(chan *intent)
	var wg sync.WaitGroup
	start := time.Now()
	for range *workers {
		wg.Go(func() {
			for in := range queue {
				place(client, *url, tokens[in.tenant], in)
			}
		})
	}
	for i, in := range intents {
		queue <- in
		if i%10 == 0 {
			queue <- in // the same request twice at the same moment
		}
	}
	close(queue)
	wg.Wait()
	fmt.Printf("sent %d requests for %d orders in %.0f s; answers lost on the way: %d; 5xx answers: %d; orders never answered: %d\n",
		sent.Load(), *n, time.Since(start).Seconds(), lost.Load(), errors5xx.Load(), gaveUp.Load())
	audit(ctx, db, intents, *stock)
}

// place sends one intent until it has an answer.
func place(client *http.Client, url, token string, in *intent) {
	body, _ := json.Marshal(map[string]any{"lines": in.lines})
	// A client that stops retrying does not know whether it has an order.
	for try := 1; try <= 30; try++ {
		req, _ := http.NewRequest(http.MethodPost, url+"/orders", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Idempotency-Key", in.key)
		sent.Add(1)
		res, err := client.Do(req)
		if err != nil {
			lost.Add(1)
		} else {
			data, rerr := io.ReadAll(res.Body)
			_ = res.Body.Close()
			var ok struct {
				OrderID int64 `json:"order_id"`
			}
			switch {
			case rerr != nil:
				lost.Add(1)
			case res.StatusCode == 201 && json.Unmarshal(data, &ok) == nil:
				in.mu.Lock()
				in.orders[ok.OrderID] = true
				in.mu.Unlock()
				return
			case res.StatusCode == 409:
				in.mu.Lock()
				in.refused = true
				in.mu.Unlock()
				return
			case res.StatusCode >= 500:
				errors5xx.Add(1)
			default:
				log.Fatalf("unexpected status %d: %s", res.StatusCode, data)
			}
		}
		time.Sleep(rand.N(time.Duration(min(try, 10)) * 20 * time.Millisecond))
	}
	gaveUp.Add(1)
}

func reset(ctx context.Context, db *pgx.Conn, stock int) {
	must := func(sql string, args ...any) {
		if _, err := db.Exec(ctx, sql, args...); err != nil {
			log.Fatal(err)
		}
	}
	must(`TRUNCATE orders, order_lines, idempotency_keys, carts, books`)
	must(`INSERT INTO books (tenant, id, title, stock)
		SELECT t, n, 'book ' || n, $1::int FROM unnest($2::text[]) t, generate_series(1, $3::int) n`,
		stock, tenants, books)
}

type key struct {
	tenant string
	book   int
}

func audit(ctx context.Context, db *pgx.Conn, intents []*intent, stock int) {
	read := func(sql string) map[key]int {
		out := map[key]int{}
		rows, err := db.Query(ctx, sql)
		if err != nil {
			log.Fatal(err)
		}
		var k key
		var v int
		if _, err := pgx.ForEachRow(rows, []any{&k.tenant, &k.book, &v}, func() error { out[k] = v; return nil }); err != nil {
			log.Fatal(err)
		}
		return out
	}
	left := read(`SELECT tenant, id, stock FROM books`)
	lines := read(`SELECT tenant, book_id, sum(qty)::int FROM order_lines GROUP BY 1, 2`)

	held := map[key]int{}
	known := map[int64]bool{}
	duplicates, refused := 0, 0
	for _, in := range intents {
		for id := range in.orders {
			known[id] = true
			for _, l := range in.lines {
				held[key{in.tenant, l.BookID}] += l.Qty
			}
		}
		if len(in.orders) > 1 {
			duplicates++
		}
		if in.refused && len(in.orders) == 0 {
			refused++
		}
	}
	var stored int
	if err := db.QueryRow(ctx, `SELECT count(*) FROM orders`).Scan(&stored); err != nil {
		log.Fatal(err)
	}

	var taken, sold, answered, oversold, stockDrift, answerDrift int
	for k, l := range left {
		t := stock - l
		taken, sold, answered = taken+t, sold+lines[k], answered+held[k]
		oversold += max(0, lines[k]-stock)
		stockDrift += abs(lines[k] - t)
		answerDrift += abs(lines[k] - held[k])
	}
	fmt.Printf("orders stored %d, orders the clients hold %d, refused as out of stock %d\n", stored, len(known), refused)
	fmt.Printf("units: stock taken %d, in order lines %d, in answers held %d\n", taken, sold, answered)
	fmt.Printf("violations: sold beyond the stock %d, lines without stock taken %d, lines no client knows of %d, requests with two answers %d\n",
		oversold, stockDrift, answerDrift, duplicates)
	fmt.Printf("AUDIT violations=%d\n", oversold+stockDrift+answerDrift+duplicates)
}

func abs(n int) int { return max(n, -n) }

func sign(file string) map[string]string {
	raw, err := os.ReadFile(file)
	if err != nil {
		log.Fatal(err)
	}
	block, _ := pem.Decode(raw)
	if block == nil {
		log.Fatal("no PEM block")
	}
	priv, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		log.Fatal(err)
	}
	out := map[string]string{}
	for _, t := range tenants {
		s, err := jwt.NewWithClaims(jwt.SigningMethodEdDSA, jwt.MapClaims{
			"iss": "https://issuer.bookstore.example", "aud": "stock", "sub": "load", "tenant": t,
			"exp": time.Now().Add(time.Hour).Unix(),
		}).SignedString(priv)
		if err != nil {
			log.Fatal(err)
		}
		out[t] = s
	}
	return out
}
