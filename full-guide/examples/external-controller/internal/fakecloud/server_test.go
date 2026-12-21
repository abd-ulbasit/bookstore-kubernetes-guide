package fakecloud

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

const tok = "lab-token"

func call(t *testing.T, srv *httptest.Server, method, path, key, body string) (int, map[string]any, http.Header) {
	t.Helper()
	req, _ := http.NewRequest(method, srv.URL+path, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+tok)
	if key != "" {
		req.Header.Set("Idempotency-Key", key)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	var m map[string]any
	_ = json.Unmarshal(b, &m)
	return resp.StatusCode, m, resp.Header
}

const body = `{"name":"books","retentionDays":30,"tags":{"owner":"ns/books"}}`

// A create is accepted at once and finishes later, and the new bucket cannot
// be read until the read lag has passed.
func TestCreateIsAsynchronousAndReadsLag(t *testing.T) {
	s := New(tok, Config{OpDelay: 300 * time.Millisecond, ReadLag: 500 * time.Millisecond}, nil)
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	code, m, _ := call(t, srv, "POST", "/v1/buckets", "", body)
	op, id := m["operation"].(string), m["resourceId"].(string)
	t.Logf("POST /v1/buckets -> %d, operation %s, resource %s", code, op, id)
	_, o, _ := call(t, srv, "GET", "/v1/operations/"+op, "", "")
	c1, _, _ := call(t, srv, "GET", "/v1/buckets/"+id, "", "")
	t.Logf("at 0ms: operation done=%v, GET bucket -> %d", o["done"], c1)
	time.Sleep(350 * time.Millisecond)
	_, o, _ = call(t, srv, "GET", "/v1/operations/"+op, "", "")
	c2, _, _ := call(t, srv, "GET", "/v1/buckets/"+id, "", "")
	t.Logf("at 350ms: operation done=%v, GET bucket -> %d (the operation is done, the read still lags)", o["done"], c2)
	time.Sleep(200 * time.Millisecond)
	c3, b, _ := call(t, srv, "GET", "/v1/buckets/"+id, "", "")
	t.Logf("at 550ms: GET bucket -> %d, state %v", c3, b["state"])
	if code != 202 || c1 != 404 || c2 != 404 || c3 != 200 || o["done"] != true {
		t.Fatal("the create did not behave as an asynchronous, lagging API")
	}
}

// The same Idempotency-Key gives the same operation and creates nothing new.
func TestIdempotencyKeyReplays(t *testing.T) {
	s := New(tok, Config{}, nil)
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	_, a, _ := call(t, srv, "POST", "/v1/buckets", "k1", body)
	_, b, _ := call(t, srv, "POST", "/v1/buckets", "k1", body)
	code, _, _ := call(t, srv, "POST", "/v1/buckets", "k1", strings.Replace(body, "30", "31", 1))
	_, c, _ := call(t, srv, "POST", "/v1/buckets", "", body)
	_, d, _ := call(t, srv, "POST", "/v1/buckets", "", body)
	t.Logf("key k1 twice: %v then %v; k1 with another body -> %d", a["resourceId"], b["resourceId"], code)
	t.Logf("no key twice: %v then %v; buckets held: %d", c["resourceId"], d["resourceId"], len(s.Buckets()))
	if a["resourceId"] != b["resourceId"] || code != 422 || len(s.Buckets()) != 3 {
		t.Fatal("idempotency keys do not behave")
	}
}

// Past the rate the API answers 429 with Retry-After, and recovers.
func TestRateLimit(t *testing.T) {
	s := New(tok, Config{RatePerSec: 5, Burst: 3}, nil)
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	var codes []int
	var retry string
	for range 6 {
		c, _, h := call(t, srv, "GET", "/v1/buckets", "", "")
		codes = append(codes, c)
		if c == 429 {
			retry = h.Get("Retry-After")
		}
	}
	time.Sleep(300 * time.Millisecond)
	again, _, _ := call(t, srv, "GET", "/v1/buckets", "", "")
	t.Logf("6 requests at once, burst 3: %v, Retry-After %q; after 300ms: %d", codes, retry, again)
	if codes[3] != 429 || retry != "1" || again != 200 {
		t.Fatal("the rate limit does not behave")
	}
}

// 500s are a share of accepted requests, from a seeded generator, so a run
// repeats. A missing token is refused first, and an outage answers 503.
func TestInjectedErrorsAndOutage(t *testing.T) {
	s := New(tok, Config{Error500Pct: 30}, nil)
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	for range 200 {
		call(t, srv, "GET", "/v1/buckets", "", "")
	}
	st := s.Stats()
	t.Logf("200 requests at 30%%: %d answered 500", st.Status500)
	s.SetConfig(Config{Down: true})
	code, _, _ := call(t, srv, "GET", "/v1/buckets", "", "")
	req, _ := http.NewRequest("GET", srv.URL+"/v1/buckets", nil)
	resp, _ := http.DefaultClient.Do(req)
	t.Logf("outage: %d; no token: %d", code, resp.StatusCode)
	if st.Status500 < 40 || st.Status500 > 80 || code != 503 || resp.StatusCode != 401 {
		t.Fatal("injected errors do not behave")
	}
}

// A fault set later applies to what is created after it. A bucket that
// already exists keeps the lag it was made with.
func TestNewLagDoesNotHideExistingBuckets(t *testing.T) {
	s := New(tok, Config{}, nil)
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	_, m, _ := call(t, srv, "POST", "/v1/buckets", "", body)
	id := m["resourceId"].(string)
	s.SetConfig(Config{ReadLag: time.Minute})
	_, m2, _ := call(t, srv, "POST", "/v1/buckets", "", body)
	c1, _, _ := call(t, srv, "GET", "/v1/buckets/"+id, "", "")
	c2, _, _ := call(t, srv, "GET", "/v1/buckets/"+m2["resourceId"].(string), "", "")
	t.Logf("read lag raised to a minute after the first create: first bucket %d, second bucket %d", c1, c2)
	if c1 != 200 || c2 != 404 {
		t.Fatal("a lag set later must not rewrite existing buckets")
	}
}
