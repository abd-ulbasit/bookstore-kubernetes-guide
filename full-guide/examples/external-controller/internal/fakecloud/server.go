// Package fakecloud is a small in-memory cloud API with the faults a real one
// has: creates and deletes that finish later (an operation to poll), reads
// that lag writes, 429s past a request rate, a share of 500s, and an outage
// switch. It is a lab fixture, not a model of any provider. The faults are
// deterministic: IDs count up, and the 500s come from a seeded generator.
package fakecloud

import (
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Config is the fault set. Zero values mean: instant, no limit, no errors.
type Config struct {
	OpDelay     time.Duration // how long a create or a delete takes to finish
	ReadLag     time.Duration // how long after a create the resource is invisible to reads
	RatePerSec  float64       // requests per second the API accepts; 0 is unlimited
	Burst       int           // the token bucket size
	Error500Pct int           // share of accepted requests answered with 500
	Down        bool          // every request is answered 503
}

type bucket struct {
	ID            string            `json:"id"`
	Name          string            `json:"name"`
	RetentionDays int               `json:"retentionDays"`
	Tags          map[string]string `json:"tags"`
	State         string            `json:"state"`
	created       time.Time
	visibleAt     time.Time // reads see the bucket from here, fixed when it was created
	readyAt       time.Time // the bucket is available from here
	deleteAt      time.Time // zero unless a delete was accepted
}

type operation struct {
	ID         string `json:"id"`
	Done       bool   `json:"done"`
	ResourceID string `json:"resourceId"`
	doneAt     time.Time
}

type createBody struct {
	Name          string            `json:"name"`
	RetentionDays int               `json:"retentionDays"`
	Tags          map[string]string `json:"tags"`
}

type keyed struct {
	fingerprint string
	op, res     string
}

// Stats counts what the data API saw. The admin endpoints are not counted.
type Stats struct {
	Requests, Status429, Status500, Status503, Status401 int
	Creates, Deletes, Replays                            int
}

type Server struct {
	mu      sync.Mutex
	cfg     Config
	token   string
	log     *slog.Logger
	rng     *rand.Rand
	buckets map[string]*bucket
	ops     map[string]*operation
	keys    map[string]keyed
	nextB   int
	nextOp  int
	tokens  float64
	last    time.Time
	stats   Stats
}

// New returns a server that accepts the bearer token. A nil logger is silent.
func New(token string, cfg Config, log *slog.Logger) *Server {
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	return &Server{cfg: cfg, token: token, log: log, rng: rand.New(rand.NewPCG(1, 2)),
		buckets: map[string]*bucket{}, ops: map[string]*operation{}, keys: map[string]keyed{},
		tokens: float64(cfg.Burst), last: time.Now()}
}

func (s *Server) Stats() Stats { s.mu.Lock(); defer s.mu.Unlock(); return s.stats }
func (s *Server) SetConfig(c Config) {
	s.mu.Lock()
	s.cfg = c
	s.tokens = float64(c.Burst)
	s.mu.Unlock()
}
func (s *Server) Config() Config { s.mu.Lock(); defer s.mu.Unlock(); return s.cfg }

// Buckets lists every bucket, visible or not, in ID order (for tests and the
// admin endpoint).
func (s *Server) Buckets() []bucket {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweep()
	out := []bucket{}
	for _, b := range s.buckets {
		out = append(out, *b)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].created.Before(out[j].created) || (out[i].created.Equal(out[j].created) && out[i].ID < out[j].ID)
	})
	return out
}

// Seed makes a bucket that is visible at once, as one made earlier by someone else.
func (s *Server) Seed(name string, days int, tags map[string]string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.add(name, days, tags, time.Now().Add(-time.Hour)).ID
}

// Remove deletes a bucket at once ("someone used the console").
func (s *Server) Remove(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, ok := s.buckets[id]
	delete(s.buckets, id)
	return ok
}

// SetRetention changes a bucket behind the controller's back.
func (s *Server) SetRetention(id string, days int) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	b, ok := s.buckets[id]
	if ok {
		b.RetentionDays = days
	}
	return ok
}

func (s *Server) add(name string, days int, tags map[string]string, created time.Time) *bucket {
	s.nextB++
	b := &bucket{ID: fmt.Sprintf("bkt-%d", s.nextB), Name: name, RetentionDays: days, Tags: tags, created: created,
		visibleAt: created.Add(s.cfg.ReadLag), readyAt: created.Add(s.cfg.OpDelay)}
	s.buckets[b.ID] = b
	return b
}

// sweep drops buckets whose delete has finished. The caller holds the lock.
func (s *Server) sweep() {
	now := time.Now()
	for id, b := range s.buckets {
		if !b.deleteAt.IsZero() && !now.Before(b.deleteAt) {
			delete(s.buckets, id)
		}
	}
}

func (s *Server) state(b *bucket, now time.Time) string {
	switch {
	case !b.deleteAt.IsZero():
		return "deleting"
	case now.Before(b.readyAt):
		return "creating"
	}
	return "available"
}

// visible: reads see a new bucket only after the ReadLag that was set when it was created.
func (s *Server) visible(b *bucket, now time.Time) bool {
	return !now.Before(b.visibleAt)
}

type rec struct {
	http.ResponseWriter
	status int
	note   string
}

func (r *rec) WriteHeader(c int) { r.status = c; r.ResponseWriter.WriteHeader(c) }

// Handler is the data API: /v1/buckets, /v1/buckets/{id}, /v1/operations/{id}.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/buckets", s.create)
	mux.HandleFunc("GET /v1/buckets", s.list)
	mux.HandleFunc("GET /v1/buckets/{id}", s.get)
	mux.HandleFunc("PATCH /v1/buckets/{id}", s.patch)
	mux.HandleFunc("DELETE /v1/buckets/{id}", s.del)
	mux.HandleFunc("GET /v1/operations/{id}", s.op)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rw := &rec{ResponseWriter: w, status: 200}
		s.guard(rw, r, mux)
		s.mu.Lock()
		s.stats.Requests++
		switch rw.status {
		case 401:
			s.stats.Status401++
		case 429:
			s.stats.Status429++
		case 500:
			s.stats.Status500++
		case 503:
			s.stats.Status503++
		}
		s.mu.Unlock()
		s.log.Info("request", "method", r.Method, "path", r.URL.Path, "status", rw.status, "note", rw.note)
	})
}

// guard applies the faults in the order a real front door does: who are you,
// are we up, are you over your rate, and the odd 500.
func (s *Server) guard(w *rec, r *http.Request, next http.Handler) {
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if subtle.ConstantTimeCompare([]byte(got), []byte(s.token)) != 1 {
		w.note = "bad or missing token"
		http.Error(w, `{"error":"unauthorized"}`, 401)
		return
	}
	s.mu.Lock()
	cfg, now := s.cfg, time.Now()
	if cfg.RatePerSec > 0 {
		s.tokens = min(float64(cfg.Burst), s.tokens+now.Sub(s.last).Seconds()*cfg.RatePerSec)
	}
	s.last = now
	over := cfg.RatePerSec > 0 && s.tokens < 1
	if cfg.RatePerSec > 0 && !over && !cfg.Down {
		s.tokens--
	}
	fail := cfg.Error500Pct > 0 && s.rng.IntN(100) < cfg.Error500Pct
	s.mu.Unlock()
	switch {
	case cfg.Down:
		w.note = "outage"
		http.Error(w, `{"error":"unavailable"}`, 503)
	case over:
		w.note = "over the rate"
		w.Header().Set("Retry-After", "1")
		http.Error(w, `{"error":"rate exceeded"}`, 429)
	case fail:
		w.note = "injected"
		http.Error(w, `{"error":"internal"}`, 500)
	default:
		next.ServeHTTP(w, r)
	}
}

func reply(w *rec, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func (s *Server) create(w http.ResponseWriter, r *http.Request) {
	rw := w.(*rec)
	var in createBody
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&in) != nil || in.Name == "" {
		http.Error(w, `{"error":"bad request"}`, 400)
		return
	}
	fp := fmt.Sprintf("%v", in)
	key := r.Header.Get("Idempotency-Key")
	s.mu.Lock()
	defer s.mu.Unlock()
	if k, ok := s.keys[key]; ok && key != "" {
		if k.fingerprint != fp {
			rw.note = "key " + key + " reused with another body"
			http.Error(w, `{"error":"idempotency key reused"}`, 422)
			return
		}
		s.stats.Replays++
		rw.note = fmt.Sprintf("replay of key %s: %s %s", key, k.op, k.res)
		reply(rw, 202, map[string]string{"operation": k.op, "resourceId": k.res})
		return
	}
	now := time.Now()
	b := s.add(in.Name, in.RetentionDays, in.Tags, now)
	s.nextOp++
	o := &operation{ID: fmt.Sprintf("op-%d", s.nextOp), ResourceID: b.ID, doneAt: now.Add(s.cfg.OpDelay)}
	s.ops[o.ID] = o
	if key != "" {
		s.keys[key] = keyed{fp, o.ID, b.ID}
	}
	s.stats.Creates++
	rw.note = fmt.Sprintf("created %s %s key=%q", o.ID, b.ID, key)
	reply(rw, 202, map[string]string{"operation": o.ID, "resourceId": b.ID})
}

func (s *Server) view(b *bucket, now time.Time) bucket {
	v := *b
	v.State = s.state(b, now)
	return v
}

func (s *Server) get(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweep()
	now := time.Now()
	b, ok := s.buckets[r.PathValue("id")]
	if !ok || !s.visible(b, now) {
		w.(*rec).note = "not found"
		http.Error(w, `{"error":"not found"}`, 404)
		return
	}
	reply(w.(*rec), 200, s.view(b, now))
}

func (s *Server) list(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweep()
	now := time.Now()
	k, v, _ := strings.Cut(r.URL.Query().Get("tag"), "=")
	out := []bucket{}
	for _, b := range s.buckets {
		if s.visible(b, now) && (k == "" || b.Tags[k] == v) {
			out = append(out, s.view(b, now))
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	w.(*rec).note = fmt.Sprintf("tag=%q matched %d", r.URL.Query().Get("tag"), len(out))
	reply(w.(*rec), 200, map[string]any{"items": out})
}

func (s *Server) patch(w http.ResponseWriter, r *http.Request) {
	var in struct {
		RetentionDays int `json:"retentionDays"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&in) != nil {
		http.Error(w, `{"error":"bad request"}`, 400)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	b, ok := s.buckets[r.PathValue("id")]
	if !ok || !s.visible(b, time.Now()) {
		http.Error(w, `{"error":"not found"}`, 404)
		return
	}
	b.RetentionDays = in.RetentionDays
	w.(*rec).note = fmt.Sprintf("retentionDays=%d", in.RetentionDays)
	reply(w.(*rec), 200, s.view(b, time.Now()))
}

func (s *Server) del(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweep()
	now := time.Now()
	b, ok := s.buckets[r.PathValue("id")]
	if !ok || !s.visible(b, now) {
		w.(*rec).note = "not found"
		http.Error(w, `{"error":"not found"}`, 404)
		return
	}
	if b.deleteAt.IsZero() {
		b.deleteAt = now.Add(s.cfg.OpDelay)
		s.stats.Deletes++
	}
	s.nextOp++
	o := &operation{ID: fmt.Sprintf("op-%d", s.nextOp), ResourceID: b.ID, doneAt: b.deleteAt}
	s.ops[o.ID] = o
	w.(*rec).note = fmt.Sprintf("deleting %s, %s", b.ID, o.ID)
	reply(w.(*rec), 202, map[string]string{"operation": o.ID, "resourceId": b.ID})
}

func (s *Server) op(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	o, ok := s.ops[r.PathValue("id")]
	if !ok {
		http.Error(w, `{"error":"not found"}`, 404)
		return
	}
	v := *o
	v.Done = !time.Now().Before(o.doneAt)
	w.(*rec).note = fmt.Sprintf("%s done=%v", o.ID, v.Done)
	reply(w.(*rec), 200, v)
}

// Admin is the lab's control panel, served on its own listener. It is not
// part of the API the controller sees, and it has no authentication: bind it
// to loopback.
func (s *Server) Admin() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /admin/stats", func(w http.ResponseWriter, _ *http.Request) {
		st := s.Stats()
		fmt.Fprintf(w, "requests=%d creates=%d replays=%d deletes=%d 401=%d 429=%d 500=%d 503=%d\n",
			st.Requests, st.Creates, st.Replays, st.Deletes, st.Status401, st.Status429, st.Status500, st.Status503)
	})
	mux.HandleFunc("POST /admin/stats/reset", func(w http.ResponseWriter, _ *http.Request) {
		s.mu.Lock()
		s.stats = Stats{}
		s.mu.Unlock()
		fmt.Fprintln(w, "stats reset")
	})
	mux.HandleFunc("GET /admin/buckets", func(w http.ResponseWriter, _ *http.Request) {
		bs := s.Buckets()
		for _, b := range bs {
			tags := []string{}
			for k, v := range b.Tags {
				tags = append(tags, k+"="+v)
			}
			sort.Strings(tags)
			fmt.Fprintf(w, "%s name=%s retentionDays=%d tags=%s\n", b.ID, b.Name, b.RetentionDays, strings.Join(tags, ","))
		}
		fmt.Fprintf(w, "%d buckets\n", len(bs))
	})
	mux.HandleFunc("POST /admin/buckets", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		days, _ := strconv.Atoi(q.Get("retentionDays"))
		k, v, _ := strings.Cut(q.Get("tag"), "=")
		fmt.Fprintln(w, s.Seed(q.Get("name"), days, map[string]string{k: v}))
	})
	mux.HandleFunc("DELETE /admin/buckets/{id}", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "removed=%v\n", s.Remove(r.PathValue("id")))
	})
	mux.HandleFunc("PATCH /admin/buckets/{id}", func(w http.ResponseWriter, r *http.Request) {
		days, _ := strconv.Atoi(r.URL.Query().Get("retentionDays"))
		fmt.Fprintf(w, "changed=%v\n", s.SetRetention(r.PathValue("id"), days))
	})
	mux.HandleFunc("GET /admin/faults", func(w http.ResponseWriter, _ *http.Request) {
		c := s.Config()
		fmt.Fprintf(w, "opDelay=%s readLag=%s ratePerSec=%g burst=%d error500Pct=%d down=%v\n",
			c.OpDelay, c.ReadLag, c.RatePerSec, c.Burst, c.Error500Pct, c.Down)
	})
	// POST /admin/faults?opDelay=3s&readLag=2s&ratePerSec=4&burst=4&error500Pct=10&down=true
	// sets the fields it names and leaves the rest; ?reset=1 first clears all.
	mux.HandleFunc("POST /admin/faults", func(w http.ResponseWriter, r *http.Request) {
		q, c := r.URL.Query(), s.Config()
		if q.Get("reset") != "" {
			c = Config{}
		}
		var err error
		if v := q.Get("opDelay"); v != "" {
			c.OpDelay, err = time.ParseDuration(v)
		}
		if v := q.Get("readLag"); v != "" && err == nil {
			c.ReadLag, err = time.ParseDuration(v)
		}
		if v := q.Get("ratePerSec"); v != "" && err == nil {
			c.RatePerSec, err = strconv.ParseFloat(v, 64)
		}
		if v := q.Get("burst"); v != "" && err == nil {
			c.Burst, err = strconv.Atoi(v)
		}
		if v := q.Get("error500Pct"); v != "" && err == nil {
			c.Error500Pct, err = strconv.Atoi(v)
		}
		if v := q.Get("down"); v != "" && err == nil {
			c.Down, err = strconv.ParseBool(v)
		}
		if err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		s.SetConfig(c)
		fmt.Fprintf(w, "opDelay=%s readLag=%s ratePerSec=%g burst=%d error500Pct=%d down=%v\n",
			c.OpDelay, c.ReadLag, c.RatePerSec, c.Burst, c.Error500Pct, c.Down)
	})
	return mux
}
