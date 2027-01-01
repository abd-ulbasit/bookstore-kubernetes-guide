// Command ask serves POST /ask. The caller's token says which tenant it is;
// nothing in the request can.
package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
	"go.opentelemetry.io/otel/exporters/stdout/stdouttrace"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/llm"
	"bookstore.example/ask-books/internal/store"
)

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func main() {
	ctx := context.Background()
	db, err := store.Open(ctx, os.Getenv("DATABASE_URL"))
	if err != nil {
		log.Fatalf("database: %v", err)
	}
	prompt, err := ask.LoadPrompt(env("PROMPT", "v1"))
	if err != nil {
		log.Fatal(err)
	}
	deadline, err := time.ParseDuration(env("DEADLINE", "20s"))
	if err != nil {
		log.Fatal(err)
	}
	// TENANT_TOKENS is "token=tenant,token=tenant", from a Secret.
	tokens := map[string]string{}
	for _, pair := range strings.Split(os.Getenv("TENANT_TOKENS"), ",") {
		if token, tenant, ok := strings.Cut(pair, "="); ok && token != "" {
			tokens[token] = tenant
		}
	}
	exporter, err := stdouttrace.New()
	if err != nil {
		log.Fatal(err)
	}
	s := ask.Service{
		Store: db, Embedders: ask.Models(os.Getenv("EMBEDDERS")),
		Answerer: llm.Client{URL: os.Getenv("ANSWERER")}, ChatName: env("ANSWER_MODEL", "unknown"),
		Prompt: prompt, Hybrid: env("SEARCH", "vector") == "hybrid", Deadline: deadline,
		Tracer: sdktrace.NewTracerProvider(sdktrace.WithBatcher(exporter)).Tracer("ask-books"),
	}
	server := &http.Server{
		Addr: ":8080", Handler: handler(s, db, tokens),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: deadline + 10*time.Second,
	}
	log.Printf("listening on :8080 prompt=%s hybrid=%v tenants=%d", prompt.Version, s.Hybrid, len(tokens))
	log.Fatal(server.ListenAndServe())
}

// indexes is the part of the store the handler needs besides the service.
type indexes interface {
	Active(context.Context) (store.Index, error)
}

func handler(s ask.Service, db indexes, tokens map[string]string) http.Handler {
	// Two at a time: the models of this lab run on CPU, and a queue that grows
	// without bound only turns every answer into a timeout.
	slots := make(chan struct{}, 2)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(http.ResponseWriter, *http.Request) {})
	mux.HandleFunc("POST /ask", func(w http.ResponseWriter, r *http.Request) {
		tenant := ""
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		for token, t := range tokens {
			if subtle.ConstantTimeCompare([]byte(token), []byte(got)) == 1 {
				tenant = t
			}
		}
		if tenant == "" {
			http.Error(w, "unknown token", http.StatusUnauthorized)
			return
		}
		var in struct {
			Question string `json:"question"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&in); err != nil ||
			strings.TrimSpace(in.Question) == "" || len(in.Question) > 500 {
			http.Error(w, `want {"question": "..."} of at most 500 bytes`, http.StatusBadRequest)
			return
		}
		select {
		case slots <- struct{}{}:
			defer func() { <-slots }()
		default:
			http.Error(w, "busy", http.StatusTooManyRequests)
			return
		}
		start := time.Now()
		// The deadline covers the database too: a request that hangs holds a slot.
		ctx, cancel := context.WithTimeout(r.Context(), s.Deadline)
		defer cancel()
		index, err := db.Active(ctx)
		if err != nil {
			http.Error(w, "no active index", http.StatusServiceUnavailable)
			return
		}
		response, err := s.Ask(ctx, tenant, index, in.Question)
		if err != nil {
			// The SQLSTATE and not the message, which can quote a value.
			var pg *pgconn.PgError
			code := ""
			if errors.As(err, &pg) {
				code = pg.Code
			}
			log.Printf("tenant=%s index=%s search failed sqlstate=%q", tenant, index.Name, code)
			http.Error(w, "search failed", http.StatusServiceUnavailable)
			return
		}
		// No question and no passage text in the log.
		log.Printf("tenant=%s index=%s passages=%d degraded=%q ms=%d", tenant, index.Name,
			len(response.Passages), response.Degraded, time.Since(start).Milliseconds())
		// The answer is a model's text over other people's documents: it is
		// sent as data, and a page that shows it must escape it.
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		_ = json.NewEncoder(w).Encode(response)
	})
	return mux
}
