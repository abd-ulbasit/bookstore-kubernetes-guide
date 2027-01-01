// Command indexer keeps the passages in step with the documents. It connects as
// the owner of the tables.
//
//	indexer init                          create the tables and the reader role
//	indexer add-index NAME WORDS MODEL    keep one more index up to date
//	indexer load TENANT DOC < file        store a new version of a document
//	indexer delete TENANT DOC
//	indexer sync                          bring every index up to date, once
//	indexer watch EVERY                   the same for ever, with /metrics
//	indexer activate NAME                 switch the service to an index
package main

import (
	"context"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"time"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/split"
	"bookstore.example/ask-books/internal/store"
)

// batch is how many passages one embedding request carries.
const batch = 32

func main() {
	if len(os.Args) < 2 {
		log.Fatal("usage: indexer init|add-index|load|delete|sync|watch|activate")
	}
	ctx := context.Background()
	db, err := store.Open(ctx, os.Getenv("DATABASE_URL"))
	// "watch" starts beside the database and tries again each round, so it does
	// not need the database to be there yet.
	if err != nil && (db.Pool == nil || os.Args[1] != "watch") {
		log.Fatalf("database: %v", err)
	}
	if err := run(ctx, db, os.Args[1], os.Args[2:]); err != nil {
		log.Fatal(err)
	}
}

func run(ctx context.Context, db store.DB, command string, args []string) error {
	need := map[string]int{"add-index": 3, "load": 2, "delete": 2, "watch": 1, "activate": 1}[command]
	if len(args) != need {
		return fmt.Errorf("%s takes %d arguments", command, need)
	}
	embedders := ask.Models(os.Getenv("EMBEDDERS"))
	switch command {
	case "init":
		return db.Init(ctx)
	case "add-index":
		words, err := strconv.Atoi(args[1])
		if err != nil || words < 1 {
			return fmt.Errorf("words: %q", args[1])
		}
		return db.AddIndex(ctx, store.Index{Name: args[0], Words: words, Model: args[2]})
	case "load":
		body, err := io.ReadAll(io.LimitReader(os.Stdin, 8<<20))
		if err != nil {
			return err
		}
		return db.Put(ctx, args[0], args[1], split.Book(string(body)))
	case "delete":
		return db.Delete(ctx, args[0], args[1])
	case "activate":
		return db.Activate(ctx, args[0])
	case "sync":
		return sync(ctx, db, embedders)
	case "watch":
		every, err := time.ParseDuration(args[0])
		if err != nil {
			return err
		}
		go metrics(db)
		for {
			// A failed round is tried again; the lag shows how long it has been.
			if err := sync(ctx, db, embedders); err != nil {
				log.Print(err)
			}
			time.Sleep(every)
		}
	}
	return fmt.Errorf("unknown command %q", command)
}

// sync does the work there is, one document and one transaction at a time, so
// that it can be stopped and started again at any point.
func sync(ctx context.Context, db store.DB, embedders map[string]ask.Model) error {
	work, err := db.Pending(ctx)
	if err != nil {
		return err
	}
	for _, w := range work {
		start := time.Now()
		var texts []string
		var vectors [][]float32
		if !w.Deleted {
			model := embedders[w.Model]
			if model == nil {
				return fmt.Errorf("no embedding model %q", w.Model)
			}
			texts = split.Words(w.Body, w.Words)
			for i := 0; i < len(texts); i += batch {
				// A server that hangs must fail the round, not stop the loop.
				call, cancel := context.WithTimeout(ctx, time.Minute)
				v, err := model.Embed(call, texts[i:min(i+batch, len(texts))])
				cancel()
				if err != nil {
					return fmt.Errorf("%s %s/%s: %w", w.Name, w.Tenant, w.Doc, err)
				}
				vectors = append(vectors, v...)
			}
		}
		if err := db.Replace(ctx, w, split.Version(w.Words), texts, vectors); err != nil {
			return err
		}
		log.Printf("index=%s tenant=%s doc=%s passages=%d took=%.0fs", w.Name, w.Tenant, w.Doc, len(texts), time.Since(start).Seconds())
	}
	return nil
}

// metrics says how far the index is behind the documents. Alert on the age: a
// deleted document is still being quoted for as long as it says.
func metrics(db store.DB) {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /metrics", func(w http.ResponseWriter, r *http.Request) {
		pending, seconds, err := db.Lag(r.Context())
		if err != nil {
			http.Error(w, "database", http.StatusServiceUnavailable)
			return
		}
		fmt.Fprintf(w, "# TYPE ask_index_pending_documents gauge\nask_index_pending_documents %d\n", pending)
		fmt.Fprintf(w, "# TYPE ask_index_lag_seconds gauge\nask_index_lag_seconds %.1f\n", seconds)
	})
	server := &http.Server{Addr: ":9090", Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	log.Fatal(server.ListenAndServe())
}
