// Command depot holds the small programs the gauntlet's app pack needs beside
// the orders service. It is built inside a copy of the orders module.
//
//	depot stock              the stock service: TLS on :8443, plain HTTP for
//	                         metrics and test controls on :9000
//	depot load               steady traffic for the orders service, metrics on :9000,
//	                         and GET /surge there for extra book reads for a while
//	depot verify URL CAFILE  one verified TLS request, and the certificate's end date
//	depot get URL            print the body of a plain HTTP GET
//	depot certs DIR          write a throwaway CA and server certificates
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	mrand "math/rand/v2"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

func main() {
	args := append(os.Args[1:], "", "", "")
	var err error
	switch args[0] {
	case "stock":
		err = stock()
	case "load":
		err = load()
	case "verify":
		err = verify(args[1], args[2])
	case "get":
		err = get(args[1])
	case "certs":
		err = certs(args[1])
	default:
		err = fmt.Errorf("usage: depot stock|load|verify|get|certs")
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "depot:", err)
		os.Exit(1)
	}
}

func env(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

// --- stock ------------------------------------------------------------------------

// delays holds how long a reservation takes. A test override ends by itself,
// so a check that is interrupted leaves nothing behind.
type delays struct {
	mu        sync.Mutex
	base      time.Duration
	test      time.Duration
	failing   bool
	testUntil time.Time
}

func (d *delays) current() (time.Duration, bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if time.Now().Before(d.testUntil) {
		if d.failing {
			return 5 * time.Millisecond, true
		}
		return d.test, false
	}
	return d.base, false
}

func stock() error {
	def, err := time.ParseDuration(env("WORK", "20ms"))
	if err != nil {
		return err
	}
	d := &delays{base: def}
	workers := make(chan struct{}, 32) // reservations worked on at once
	reg := prometheus.NewRegistry()
	served := prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "reservations_total", Help: "Reservations asked for, by outcome."}, []string{"result"})
	took := prometheus.NewHistogram(prometheus.HistogramOpts{
		Name: "reservation_duration_seconds", Help: "Queue and work time of a reservation.",
		Buckets: prometheus.DefBuckets})
	reg.MustRegister(served, took, collectors.NewGoCollector())

	api := http.NewServeMux()
	api.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprintln(w, "ok") })
	api.HandleFunc("POST /reserve", func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		defer func() { took.Observe(time.Since(start).Seconds()) }()
		select {
		case workers <- struct{}{}:
		case <-r.Context().Done():
			served.WithLabelValues("abandoned_in_queue").Inc()
			return
		}
		defer func() { <-workers }()
		// Work that has started is finished, whether or not the caller waits.
		work, fail := d.current()
		time.Sleep(work)
		switch {
		case fail:
			served.WithLabelValues("error").Inc()
			http.Error(w, "unavailable", http.StatusServiceUnavailable)
		case r.Context().Err() != nil:
			served.WithLabelValues("nobody_waiting").Inc()
		default:
			served.WithLabelValues("reserved").Inc()
			w.WriteHeader(http.StatusCreated)
		}
	})

	control := http.NewServeMux()
	control.Handle("GET /metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{}))
	control.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprintln(w, "ok") })
	control.HandleFunc("GET /delay", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		d.mu.Lock()
		defer d.mu.Unlock()
		if v, err := time.ParseDuration(q.Get("for")); err == nil {
			d.testUntil = time.Now().Add(v)
			d.failing = q.Get("fail") != ""
			d.test, _ = time.ParseDuration(q.Get("test"))
		}
		fmt.Fprintf(w, "work=%s\n", d.base)
	})

	cert, key := env("TLS_CERT", "/tls/tls.crt"), env("TLS_KEY", "/tls/tls.key")
	errs := make(chan error, 2)
	go func() {
		errs <- (&http.Server{Addr: ":9000", Handler: control, ReadHeaderTimeout: 5 * time.Second}).ListenAndServe()
	}()
	go func() {
		srv := &http.Server{Addr: ":8443", Handler: api, ReadHeaderTimeout: 5 * time.Second,
			TLSConfig: &tls.Config{MinVersion: tls.VersionTLS13}}
		errs <- srv.ListenAndServeTLS(cert, key)
	}()
	slog.Info("stock listening", "tls", ":8443", "control", ":9000")
	return <-errs
}

// --- load -------------------------------------------------------------------------

func load() error {
	base := env("TARGET", "http://orders:8080")
	reg := prometheus.NewRegistry()
	total := prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "load_requests_total", Help: "Requests the load generator finished."}, []string{"route", "code"})
	took := prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name: "load_request_duration_seconds", Help: "Time the caller waited.",
		Buckets: prometheus.DefBuckets}, []string{"route"})
	reg.MustRegister(total, took, collectors.NewGoCollector())
	client := &http.Client{Timeout: 3 * time.Second,
		Transport: &http.Transport{MaxIdleConns: 500, MaxIdleConnsPerHost: 500}}
	slots := make(chan struct{}, 500)

	// fire starts one request and does not wait for it.
	fire := func(route string, send func() (*http.Response, error)) {
		select {
		case slots <- struct{}{}:
		default:
			total.WithLabelValues(route, "not_sent").Inc()
			return
		}
		go func() {
			defer func() { <-slots }()
			start := time.Now()
			code := "no_answer"
			if resp, err := send(); err == nil {
				_, _ = io.Copy(io.Discard, resp.Body)
				_ = resp.Body.Close()
				code = strconv.Itoa(resp.StatusCode)
			}
			took.WithLabelValues(route).Observe(time.Since(start).Seconds())
			total.WithLabelValues(route, code).Inc()
		}()
	}
	// Open loop: a request starts on time whether or not earlier ones ended.
	run := func(route, rateVar, def string, send func() (*http.Response, error)) {
		rate, err := strconv.Atoi(env(rateVar, def))
		if err != nil || rate < 1 {
			return
		}
		for range time.Tick(time.Second / time.Duration(rate)) {
			fire(route, send)
		}
	}
	order := func() (*http.Response, error) {
		return client.Post(base+"/orders", "application/json",
			strings.NewReader(fmt.Sprintf(`{"book_id":%d,"qty":1}`, 1+mrand.IntN(100))))
	}
	book := func() (*http.Response, error) {
		return client.Get(base + "/books/" + strconv.Itoa(1+mrand.IntN(100)))
	}
	go run("orders", "ORDER_RATE", "60", order)
	go run("books", "BOOK_RATE", "30", book)
	// A surge is extra reads of five books that stop by themselves. So few
	// books are read from the cache nearly every time.
	popular := func() (*http.Response, error) {
		return client.Get(base + "/books/" + strconv.Itoa(1+mrand.IntN(5)))
	}
	var extra surge
	go func() {
		for range time.Tick(100 * time.Millisecond) {
			for range extra.current() / 10 {
				fire("books", popular)
			}
		}
	}()
	mux := http.NewServeMux()
	mux.Handle("GET /metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{}))
	mux.HandleFunc("GET /surge", extra.handle)
	return (&http.Server{Addr: env("LISTEN", ":9000"), Handler: mux, ReadHeaderTimeout: 5 * time.Second}).ListenAndServe()
}

// surge is the extra book reads a second that are asked for, and until when.
type surge struct {
	mu    sync.Mutex
	rate  int
	until time.Time
}

func (s *surge) current() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	if time.Now().After(s.until) {
		return 0
	}
	return s.rate
}

// handle serves /surge?books=90&for=5m.
func (s *surge) handle(w http.ResponseWriter, r *http.Request) {
	rate, errRate := strconv.Atoi(r.URL.Query().Get("books"))
	length, errFor := time.ParseDuration(r.URL.Query().Get("for"))
	if errRate != nil || errFor != nil || rate < 0 || rate > 500 {
		http.Error(w, "want books=0..500 and for=DURATION", http.StatusBadRequest)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.rate, s.until = rate, time.Now().Add(length)
	fmt.Fprintln(w, "ok")
}

// --- small tools ------------------------------------------------------------------

func get(url string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	_, err = io.Copy(os.Stdout, resp.Body)
	if err == nil && resp.StatusCode >= 300 {
		err = fmt.Errorf("status %d", resp.StatusCode)
	}
	return err
}

func verify(url, caFile string) error {
	data, err := os.ReadFile(caFile)
	if err != nil {
		return err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(data) {
		return fmt.Errorf("%s holds no certificate", caFile)
	}
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
		TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS13, RootCAs: pool}}}
	resp, err := client.Get(url)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	end := resp.TLS.PeerCertificates[0].NotAfter
	fmt.Printf("verified: status %d, the certificate ends %s\n", resp.StatusCode, end.UTC().Format(time.RFC3339))
	if time.Until(end) < 24*time.Hour {
		return fmt.Errorf("the certificate ends within a day")
	}
	return nil
}

// certs writes ca.crt, ca.key and the server certificates the pack uses for
// the stock service.
func certs(dir string) error {
	write := func(name, kind string, der []byte) error {
		return os.WriteFile(filepath.Join(dir, name), pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: der}), 0o600)
	}
	key := func(name string) (*ecdsa.PrivateKey, error) {
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return nil, err
		}
		der, err := x509.MarshalPKCS8PrivateKey(k)
		if err != nil {
			return nil, err
		}
		return k, write(name, "PRIVATE KEY", der)
	}
	now := time.Now()
	caKey, err := key("ca.key")
	if err != nil {
		return err
	}
	ca := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "gauntlet lab CA"},
		NotBefore: now.Add(-90 * 24 * time.Hour), NotAfter: now.Add(365 * 24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	if err != nil {
		return err
	}
	if err := write("ca.crt", "CERTIFICATE", der); err != nil {
		return err
	}
	for i, leaf := range []struct {
		name        string
		from, until time.Time
	}{
		{"tls", now.Add(-time.Hour), now.Add(30 * 24 * time.Hour)},
		{"old", now.Add(-30 * 24 * time.Hour), now.Add(-time.Hour)},
	} {
		k, err := key(leaf.name + ".key")
		if err != nil {
			return err
		}
		c := &x509.Certificate{
			SerialNumber: big.NewInt(int64(i + 2)), Subject: pkix.Name{CommonName: "stock"},
			DNSNames:  []string{"stock", "stock.g-app.svc", "stock.g-app.svc.cluster.local"},
			NotBefore: leaf.from, NotAfter: leaf.until,
			KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		}
		der, err := x509.CreateCertificate(rand.Reader, c, ca, &k.PublicKey, caKey)
		if err != nil {
			return err
		}
		if err := write(leaf.name+".crt", "CERTIFICATE", der); err != nil {
			return err
		}
	}
	return nil
}
