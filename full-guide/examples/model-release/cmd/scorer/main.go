// Command scorer checks a model's digest, scores a running llama.cpp server on a
// question set, and shows and compares scorings. The evaluation Job runs it, and a
// person can run the same steps by hand.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	v1 "bookstore.example/model-release/api/v1alpha1"
	"bookstore.example/model-release/internal/gate"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "scorer:", err)
		// A container's termination message is where the controller looks.
		_ = os.WriteFile("/dev/termination-log", []byte(err.Error()), 0o644)
		if errors.Is(err, gate.ErrMismatch) {
			os.Exit(gate.MismatchExit)
		}
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("want verify, score, compare, show or spread")
	}
	f := flag.NewFlagSet(args[0], flag.ContinueOnError)
	url := f.String("url", "http://127.0.0.1:8080", "llama.cpp server")
	questions := f.String("questions", "", "question set file")
	shard := f.Int("shard", 0, "index of this shard")
	shards := f.Int("shards", 1, "number of shards")
	prompt := f.String("prompt", "chat", "multiple choice prompt: chat or raw")
	out := f.String("out", "", "result file")
	same := f.Bool("same-model", false, "also require the chosen answers to agree")
	if err := f.Parse(args[1:]); err != nil {
		return err
	}
	switch args[0] {
	case "verify": // verify FILE SHA256 [FILE SHA256...]
		for i := 0; i+1 < f.NArg(); i += 2 {
			if err := gate.CheckFile(f.Arg(i), f.Arg(i+1)); err != nil {
				return err
			}
			fmt.Println("verified", f.Arg(i + 1)[:12])
		}
		return nil
	}
	switch args[0] {
	case "score":
		var q gate.Questions
		if err := readJSON(*questions, &q); err != nil {
			return err
		}
		if *shards < 1 || *shard < 0 || *shard >= *shards {
			return fmt.Errorf("shard %d of %d", *shard, *shards)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
		defer cancel()
		e := gate.Engine{URL: *url, Raw: *prompt == "raw"}
		if err := e.Ready(ctx); err != nil {
			return err
		}
		t := time.Now()
		r, err := e.Run(ctx, q, *shard, *shards)
		if err != nil {
			return err
		}
		b, err := json.Marshal(r)
		if err != nil {
			return err
		}
		fmt.Fprintf(os.Stderr, "scored %d multiple choice and %d short answers in %s\n",
			gate.Score(r).N, len(r.Gen), time.Since(t).Round(time.Second))
		return os.WriteFile(*out, b, 0o644)
	case "compare": // compare RELEASE CANDIDATE
		var b, c gate.Result
		if err := readJSON(f.Arg(0), &b); err != nil {
			return err
		}
		if err := readJSON(f.Arg(1), &c); err != nil {
			return err
		}
		m := v1.Margins{Accuracy: 30, GoldProbability: 20, Contains: 30, Agreement: 950}
		s, why, err := gate.Compare(b, c, m, *same)
		if err != nil {
			return err
		}
		for _, x := range []struct {
			name string
			r    gate.Result
		}{{"release", b}, {"candidate", c}} {
			t := gate.Score(x.r)
			fmt.Printf("%-9s right %d of %d, probability of the right choice %.3f, answers that hold a right answer %d of %d\n",
				x.name, t.Right, t.N, t.GoldProb, t.Holds, t.Answers)
		}
		verdict := "pass"
		if !s.Pass {
			verdict = "BLOCK " + why
		}
		fmt.Printf("drop in thousandths: accuracy %d, probability %d, answers %d; same choice %d: %s\n",
			s.AccuracyDrop, s.GoldProbDrop, s.ContainsDrop, s.Agreement, verdict)
		return nil
	case "show": // show RESULT
		var r gate.Result
		if err := readJSON(f.Arg(0), &r); err != nil {
			return err
		}
		t := gate.Score(r)
		fmt.Printf("right %d of %d (%.3f), probability of the right choice %.3f\n",
			t.Right, t.N, float64(t.Right)/float64(t.N), t.GoldProb)
		return nil
	case "spread": // spread RESULT N,N,...
		var r gate.Result
		if err := readJSON(f.Arg(0), &r); err != nil {
			return err
		}
		for _, s := range strings.Split(f.Arg(1), ",") {
			n, err := strconv.Atoi(s)
			if err != nil || n < 1 {
				return fmt.Errorf("bad size %q", s)
			}
			lo, hi := gate.Spread(r, n)
			fmt.Printf("%4d questions drawn: accuracy %.3f to %.3f (95 percent of 2000 draws)\n", n, lo, hi)
		}
		return nil
	}
	return fmt.Errorf("unknown command %q", args[0])
}

func readJSON(path string, v any) error {
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}
