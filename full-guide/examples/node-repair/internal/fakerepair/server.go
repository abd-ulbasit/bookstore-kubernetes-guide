// Package fakerepair stands in for whatever repairs hardware. It repairs
// nothing: a repair is "done" once a delay has passed. It does keep the one
// promise the controller relies on, that a key starts one repair.
package fakerepair

import (
	"encoding/json"
	"net/http"
	"sync"
	"time"
)

type job struct {
	Node    string    `json:"node"`
	Started time.Time `json:"-"`
	Calls   int       `json:"calls"`
}

type Server struct {
	Delay time.Duration
	Now   func() time.Time

	mu   sync.Mutex
	jobs map[string]*job
}

// Handler serves PUT /repairs/{key}, GET /stats and GET /healthz.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("PUT /repairs/{key}", func(w http.ResponseWriter, req *http.Request) {
		var body struct{ Node string }
		if err := json.NewDecoder(http.MaxBytesReader(w, req.Body, 1024)).Decode(&body); err != nil || body.Node == "" {
			http.Error(w, "node is required", http.StatusBadRequest)
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.jobs == nil {
			s.jobs = map[string]*job{}
		}
		j := s.jobs[req.PathValue("key")]
		if j == nil {
			j = &job{Node: body.Node, Started: s.Now()}
			s.jobs[req.PathValue("key")] = j
		}
		j.Calls++
		state := "running"
		if s.Now().Sub(j.Started) >= s.Delay {
			state = "done"
		}
		_ = json.NewEncoder(w).Encode(map[string]string{"state": state})
	})
	mux.HandleFunc("GET /stats", func(w http.ResponseWriter, _ *http.Request) {
		s.mu.Lock()
		defer s.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"repairs": len(s.jobs), "byKey": s.jobs})
	})
	mux.HandleFunc("GET /healthz", func(http.ResponseWriter, *http.Request) {})
	return mux
}
