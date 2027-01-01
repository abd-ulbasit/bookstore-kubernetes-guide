// Command evalgate is the gate a change to the prompt, the passage size, the
// search or the embedding model has to pass.
//
//	evalgate run -index NAME [-prompt v1] [-hybrid] [-answers] > report.json
//	evalgate compare -max-net 2 old.json new.json     exit 1: blocked
//	evalgate ann -index NAME                          approximate against exact
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"slices"
	"time"

	"go.opentelemetry.io/otel/trace/noop"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/eval"
	"bookstore.example/ask-books/internal/llm"
	"bookstore.example/ask-books/internal/store"
)

func main() {
	if len(os.Args) < 2 {
		fail(2, fmt.Errorf("usage: evalgate run|compare|ann"))
	}
	command := os.Args[1]
	flags := flag.NewFlagSet(command, flag.ExitOnError)
	var (
		index    = flags.String("index", "", "index to score (default: the active one)")
		prompt   = flags.String("prompt", "v1", "prompt version")
		hybrid   = flags.Bool("hybrid", false, "join the text search to the vector search")
		answers  = flags.Bool("answers", false, "ask the model as well as the search")
		file     = flags.String("questions", "/questions.tsv", "question file")
		book     = flags.String("book", "", "only the questions of one book")
		every    = flags.Int("every", 1, "only every Nth question")
		maxNet   = flags.Int("max-net", 2, "questions a group may lose, net")
		deadline = flags.Duration("deadline", 2*time.Minute, "for one question")
	)
	_ = flags.Parse(os.Args[2:])
	if command == "compare" {
		compare(flags.Args(), *maxNet)
		return
	}
	ctx := context.Background()
	db, err := store.Open(ctx, os.Getenv("DATABASE_URL"))
	if err != nil {
		fail(2, err)
	}
	chosen, err := db.Active(ctx)
	if *index != "" {
		chosen, err = db.ByName(ctx, *index)
	}
	if err != nil {
		fail(2, fmt.Errorf("index %q: %w", *index, err))
	}
	p, err := ask.LoadPrompt(*prompt)
	if err != nil {
		fail(2, err)
	}
	f, err := os.Open(*file)
	if err != nil {
		fail(2, err)
	}
	questions, err := eval.Read(f)
	if err != nil {
		fail(2, err)
	}
	if *book != "" {
		questions = slices.DeleteFunc(questions, func(q eval.Question) bool { return q.Book != *book })
	}
	var picked []eval.Question
	for i := 0; i < len(questions); i += max(1, *every) {
		picked = append(picked, questions[i])
	}
	s := ask.Service{
		Store: db, Embedders: ask.Models(os.Getenv("EMBEDDERS")), Answerer: llm.Client{URL: os.Getenv("ANSWERER")},
		ChatName: os.Getenv("ANSWER_MODEL"), Prompt: p, Hybrid: *hybrid, Deadline: *deadline,
		Tracer: noop.NewTracerProvider().Tracer(""),
	}
	switch command {
	case "run":
		report, err := eval.Run(ctx, s, chosen, picked, *answers)
		if err != nil {
			fail(2, err)
		}
		if err := json.NewEncoder(os.Stdout).Encode(report); err != nil {
			fail(2, err)
		}
	case "ann":
		if err := eval.ANN(ctx, os.Stdout, db, s, chosen, picked); err != nil {
			fail(2, err)
		}
	default:
		fail(2, fmt.Errorf("unknown command %q", command))
	}
}

// compare exits 0 for pass, 1 for blocked and 2 when it could not judge, so
// that a broken run never reads as a pass.
func compare(files []string, maxNet int) {
	if len(files) != 2 {
		fail(2, fmt.Errorf("compare takes two reports"))
	}
	var reports [2]eval.Report
	for i, name := range files {
		f, err := os.Open(name)
		if err == nil {
			err = json.NewDecoder(io.LimitReader(f, 16<<20)).Decode(&reports[i])
			_ = f.Close()
		}
		if err == nil && len(reports[i].Results) == 0 {
			err = fmt.Errorf("no results")
		}
		if err != nil {
			fail(2, fmt.Errorf("%s: %w", name, err))
		}
	}
	changes, err := eval.Compare(reports[0], reports[1])
	if err != nil {
		fail(2, err)
	}
	blocked := eval.Gate(os.Stdout, changes, maxNet)
	for _, reason := range blocked {
		fmt.Println("BLOCKED:", reason)
	}
	if len(blocked) > 0 {
		os.Exit(1)
	}
	fmt.Println("PASSED")
}

func fail(code int, err error) {
	fmt.Fprintln(os.Stderr, "evalgate:", err)
	os.Exit(code)
}
