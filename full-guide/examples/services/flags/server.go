package books

import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"time"

	"github.com/open-feature/go-sdk/openfeature"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// NewEvaluationMetrics returns an OpenFeature hook that counts every flag
// evaluation. The flag service cannot count them: in in-process mode the
// evaluation happens here. Finally runs after successes and errors alike.
func NewEvaluationMetrics(reg prometheus.Registerer) openfeature.Hook {
	m := evaluationMetrics{total: prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "feature_flag_evaluations_total",
		Help: "Flag evaluations by flag, variant, reason and error code.",
	}, []string{"flag", "variant", "reason", "error_code"})}
	reg.MustRegister(m.total)
	return m
}

type evaluationMetrics struct {
	openfeature.UnimplementedHook
	total *prometheus.CounterVec
}

func (m evaluationMetrics) Finally(_ context.Context, hc openfeature.HookContext,
	d openfeature.InterfaceEvaluationDetails, _ openfeature.HookHints) {
	m.total.WithLabelValues(hc.FlagKey(), d.Variant, string(d.Reason), string(d.ErrorCode)).Inc()
}

// Options change how the server behaves; the zero value is the correct one.
type Options struct {
	// ReadTwice is the deliberate mistake of step 7: read the flag once to find
	// and again to rank, so that a change in between mixes both engines.
	ReadTwice bool
	// Work stands for the time between the two stages.
	Work time.Duration
}

// Server answers searches.
type Server struct {
	flags    *Flags
	options  Options
	searches *prometheus.CounterVec
}

// NewServer builds a server and registers its metrics.
func NewServer(flags *Flags, reg prometheus.Registerer, options Options) *Server {
	s := &Server{flags: flags, options: options, searches: prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "books_search_total",
		Help: "Searches by the engine that ran and the outcome.",
	}, []string{"engine", "outcome"})}
	reg.MustRegister(s.searches)
	return s
}

// Response is the answer to a search.
type Response struct {
	FoundBy  string   `json:"found_by,omitempty"`
	RankedBy string   `json:"ranked_by,omitempty"`
	Titles   []string `json:"titles,omitempty"`
	Error    string   `json:"error,omitempty"`
}

// Handler serves /search, /healthz and, if there is a gatherer, /metrics.
// /healthz says nothing about flags: a flag service that is down must not make
// the kubelet restart the program.
func (s *Server) Handler(g prometheus.Gatherer) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /search", s.search)
	mux.HandleFunc("GET /healthz", func(http.ResponseWriter, *http.Request) {})
	if g != nil {
		mux.Handle("GET /metrics", promhttp.HandlerFor(g, promhttp.HandlerOpts{}))
	}
	return mux
}

func (s *Server) search(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	req := Request{User: r.Header.Get("X-User-ID"), Tenant: r.Header.Get("X-Tenant-ID"), ID: r.Header.Get("X-Request-ID")}
	if !s.flags.SearchEnabled(ctx, req) {
		s.searches.WithLabelValues("none", "off").Inc()
		reply(w, http.StatusServiceUnavailable, Response{Error: "search is switched off"})
		return
	}

	// One read per request: this value is used from here to the response.
	engine := s.flags.Engine(ctx, req)
	titles, err := engine.Find(r.URL.Query().Get("q"))
	if err != nil {
		s.searches.WithLabelValues(engine.Name(), "error").Inc()
		reply(w, http.StatusInternalServerError, Response{FoundBy: engine.Name(), Error: err.Error()})
		return
	}
	time.Sleep(s.options.Work)
	ranker := engine
	if s.options.ReadTwice {
		ranker = s.flags.Engine(ctx, req)
	}
	s.searches.WithLabelValues(engine.Name(), "ok").Inc()
	reply(w, http.StatusOK, Response{FoundBy: engine.Name(), RankedBy: ranker.Name(), Titles: rank(titles, ranker)})
}

// rank orders results: the old engine by title, the new one shortest first.
func rank(titles []string, by Engine) []string {
	slices.Sort(titles)
	if by == New {
		slices.SortStableFunc(titles, func(a, b string) int { return len(a) - len(b) })
	}
	return titles
}

func reply(w http.ResponseWriter, code int, body Response) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(body)
}
