// Package ask answers a question from a tenant's documents.
package ask

import (
	"context"
	"strings"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"bookstore.example/ask-books/internal/llm"
	"bookstore.example/ask-books/internal/split"
	"bookstore.example/ask-books/internal/store"
)

// Returned is how many passages a caller gets; Read is how many of them the
// model reads. A small model does worse with more text, and takes longer.
const (
	Returned = 5
	Read     = 3
)

// queryPrefix is what each embedding model was trained to see before a
// question, and not before a passage. Embedding is not symmetric.
var queryPrefix = map[string]string{
	"bge":    "Represent this sentence for searching relevant passages: ",
	"arctic": "Represent this sentence for searching relevant passages: ",
}

// Searcher is the part of the store that answering needs.
type Searcher interface {
	Search(ctx context.Context, tenant, index string, vector []float32, query string, hybrid bool, k int) ([]store.Passage, error)
}

// Model is a server that embeds or answers.
type Model interface {
	Embed(ctx context.Context, texts []string) ([][]float32, error)
	Chat(ctx context.Context, system, user string) (string, error)
}

// Service holds what does not change between requests.
type Service struct {
	Store     Searcher
	Embedders map[string]Model // by the model name of an index
	Answerer  Model
	ChatName  string
	Prompt    Prompt
	Hybrid    bool
	// Deadline covers a whole request. A quarter of it is for embedding the
	// question, so that a slow embedding model leaves time to answer.
	Deadline time.Duration
	Tracer   trace.Tracer
}

// Models builds clients from "bge=http://a:8080,arctic=http://b:8080".
func Models(list string) map[string]Model {
	m := map[string]Model{}
	for _, pair := range strings.Split(list, ",") {
		if name, url, ok := strings.Cut(pair, "="); ok {
			m[name] = llm.Client{URL: url}
		}
	}
	return m
}

// Response always has the passages. Answer is empty when no model could give
// one, and Degraded says why.
type Response struct {
	Answer   string          `json:"answer"`
	Passages []store.Passage `json:"passages"`
	Index    string          `json:"index"`
	Prompt   string          `json:"prompt"`
	Degraded string          `json:"degraded,omitempty"`
}

// Find returns the passages for a question. Without the embedding model it
// still searches the words, and says so.
func (s Service) Find(ctx context.Context, tenant string, index store.Index, question string) ([]store.Passage, string, error) {
	search, cancel := context.WithTimeout(ctx, s.Deadline/4)
	defer cancel()
	var vector []float32
	degraded := "no embedding model for " + index.Model + ": searched the words only"
	if m := s.Embedders[index.Model]; m != nil {
		v, err := m.Embed(search, []string{queryPrefix[index.Model] + question})
		if err == nil {
			vector, degraded = v[0], ""
		} else {
			degraded = "the embedding model did not answer: searched the words only"
		}
	}
	// ctx and not search: a model that used up its share must not take the
	// database query with it.
	found, err := s.Store.Search(ctx, tenant, index.Name, vector, question, s.Hybrid, Returned)
	return found, degraded, err
}

// Ask finds passages and lets the model answer from the first Read of them.
func (s Service) Ask(ctx context.Context, tenant string, index store.Index, question string) (Response, error) {
	ctx, cancel := context.WithTimeout(ctx, s.Deadline)
	defer cancel()
	ctx, span := s.Tracer.Start(ctx, "ask", trace.WithAttributes(
		attribute.String("ask.tenant", tenant),
		attribute.String("ask.index", index.Name),
		attribute.String("ask.splitter", split.Version(index.Words)),
		attribute.String("ask.embedding.model", index.Model),
		attribute.String("ask.prompt.version", s.Prompt.Version),
		attribute.Bool("ask.hybrid", s.Hybrid),
	))
	defer span.End()

	// One span for each kind of work, so that the model's seconds are not
	// counted as retrieval.
	retrieval, step := s.Tracer.Start(ctx, "retrieval", trace.WithAttributes(
		attribute.String("gen_ai.operation.name", "retrieval")))
	found, degraded, err := s.Find(retrieval, tenant, index, question)
	step.End()
	if err != nil {
		span.SetAttributes(attribute.String("error.type", "search"))
		return Response{}, err
	}
	// Identifiers only. The question and the passages are people's text.
	ids := make([]int64, len(found))
	for i, p := range found {
		ids[i] = p.ID
	}
	span.SetAttributes(attribute.Int64Slice("ask.passage.ids", ids))
	r := Response{Passages: found, Index: index.Name, Prompt: s.Prompt.Version, Degraded: degraded}
	if len(found) == 0 {
		span.SetAttributes(attribute.String("ask.degraded", r.Degraded))
		return r, nil
	}
	system, user := s.Prompt.Render(question, found[:min(Read, len(found))])
	chat, step := s.Tracer.Start(ctx, "chat "+s.ChatName, trace.WithAttributes(
		attribute.String("gen_ai.operation.name", "chat"),
		attribute.String("gen_ai.request.model", s.ChatName)))
	answer, err := s.Answerer.Chat(chat, system, user)
	if err != nil {
		step.SetAttributes(attribute.String("error.type", "chat"))
	}
	step.End()
	if err != nil {
		r.Degraded = strings.TrimPrefix(r.Degraded+"; the answering model did not answer: passages only", "; ")
	}
	r.Answer = strings.TrimSpace(answer)
	span.SetAttributes(attribute.String("ask.degraded", r.Degraded))
	return r, nil
}
