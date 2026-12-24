package gate

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// Engine talks to one llama.cpp server.
type Engine struct {
	URL string
	// Raw scores multiple choice on the bare prompt, without the model's chat
	// template. The lab uses it to show what that cannot see.
	Raw bool
}

func (e Engine) call(ctx context.Context, path string, in, out any) error {
	body, err := json.Marshal(in)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, e.URL+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(res.Body, 300))
		return fmt.Errorf("%s: %s: %s", path, res.Status, msg)
	}
	return json.NewDecoder(res.Body).Decode(out)
}

// Ready waits until the server has loaded its model.
func (e Engine) Ready(ctx context.Context) error {
	for {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, e.URL+"/health", nil)
		if err != nil {
			return err
		}
		if res, err := http.DefaultClient.Do(req); err == nil {
			res.Body.Close()
			if res.StatusCode == http.StatusOK {
				return nil
			}
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("the engine never became ready: %w", ctx.Err())
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func (e Engine) tokens(ctx context.Context, text string, special bool) ([]int, error) {
	var out struct{ Tokens []int }
	err := e.call(ctx, "/tokenize", map[string]any{"content": text, "add_special": special, "parse_special": true}, &out)
	return out.Tokens, err
}

// forced returns the log-probability of the tokens next after the tokens head.
// llama-server does not report the probability of text it is given, so the
// server is made to generate exactly these tokens with a grammar, and reports
// the probability each had before the grammar was applied.
func (e Engine) forced(ctx context.Context, head, next []int) (float64, error) {
	g := "root ::="
	for _, t := range next {
		g += fmt.Sprintf(" <[%d]>", t)
	}
	var out struct {
		Tokens []int
		Probs  []struct{ Logprob *float64 } `json:"completion_probabilities"`
	}
	err := e.call(ctx, "/completion", map[string]any{"prompt": head, "n_predict": len(next), "temperature": 0,
		"n_probs": 1, "cache_prompt": true, "return_tokens": true, "grammar": g}, &out)
	if err != nil {
		return 0, err
	}
	if !slices.Equal(out.Tokens, next) || len(out.Probs) != len(next) {
		return 0, fmt.Errorf("asked for tokens %v, got %v", next, out.Tokens)
	}
	sum := 0.0
	for _, p := range out.Probs {
		if p.Logprob == nil {
			return 0, fmt.Errorf("the engine returned no probability")
		}
		sum += *p.Logprob
	}
	return sum, nil
}

// choose returns the chosen option and the probability of the right one.
func (e Engine) choose(ctx context.Context, question string, choices []string, right int) (int, float64, error) {
	prompt := "Question: " + question + "\nAnswer:"
	if !e.Raw {
		var out struct{ Prompt string }
		msg := []map[string]string{{"role": "user", "content": "Question: " + question + "\nAnswer with the correct option only."}}
		if err := e.call(ctx, "/apply-template", map[string]any{"messages": msg}, &out); err != nil {
			return 0, 0, err
		}
		prompt = out.Prompt
	}
	head, err := e.tokens(ctx, prompt, true)
	if err != nil {
		return 0, 0, err
	}
	lp := make([]float64, len(choices))
	for i, c := range choices {
		h, next := head, []int(nil)
		if e.Raw {
			// A token may span the space between prompt and choice, so the
			// split is where the two tokenizations part.
			full, err := e.tokens(ctx, prompt+" "+c, true)
			if err != nil {
				return 0, 0, err
			}
			n := 0
			for n < len(head) && n < len(full) && head[n] == full[n] {
				n++
			}
			h, next = full[:n], full[n:]
		} else if next, err = e.tokens(ctx, c, false); err != nil {
			return 0, 0, err
		}
		if lp[i], err = e.forced(ctx, h, next); err != nil {
			return 0, 0, err
		}
	}
	best := slices.Index(lp, slices.Max(lp))
	sum := 0.0
	for _, x := range lp {
		sum += math.Exp(x - lp[best])
	}
	return best, math.Exp(lp[right]-lp[best]) / sum, nil
}

var (
	punct    = regexp.MustCompile("[!-/:-@\\[-`{-~]")
	articles = regexp.MustCompile(`\b(a|an|the)\b`)
)

// normal is the usual SQuAD normalisation: case, punctuation, articles, spaces.
func normal(s string) string {
	s = punct.ReplaceAllString(strings.ToLower(s), "")
	return " " + strings.Join(strings.Fields(articles.ReplaceAllString(s, " ")), " ") + " "
}

// Contains reports whether the answer holds one of the right answers as words.
func Contains(answer string, right []string) bool {
	got := normal(answer)
	return slices.ContainsFunc(right, func(r string) bool {
		n := normal(r)
		return strings.TrimSpace(n) != "" && strings.Contains(got, n)
	})
}

func (e Engine) answer(ctx context.Context, passage, question string) (string, error) {
	var out struct {
		Choices []struct{ Message struct{ Content string } }
	}
	msg := []map[string]string{{"role": "user", "content": passage + "\n\nQuestion: " + question + "\nAnswer in a few words."}}
	err := e.call(ctx, "/v1/chat/completions", map[string]any{"messages": msg, "max_tokens": 24, "temperature": 0}, &out)
	if err != nil || len(out.Choices) == 0 {
		return "", fmt.Errorf("no answer: %w", err)
	}
	return out.Choices[0].Message.Content, nil
}

// each runs f for the questions of one shard, four at a time (the server has
// four slots). The first error stops the shard: a half-scored model is not a
// result.
func each(n, shard, shards int, f func(i, at int) error) error {
	var wg sync.WaitGroup
	var mu sync.Mutex
	var first error
	slots := make(chan struct{}, 4)
	for i, at := shard, 0; i < n; i, at = i+shards, at+1 {
		slots <- struct{}{}
		mu.Lock()
		stop := first != nil
		mu.Unlock()
		if stop {
			break
		}
		wg.Go(func() {
			defer func() { <-slots }()
			if err := f(i, at); err != nil {
				mu.Lock()
				defer mu.Unlock()
				if first == nil {
					first = fmt.Errorf("question %d: %w", i, err)
				}
			}
		})
	}
	wg.Wait()
	return first
}

// Run scores shard `shard` of `shards`.
func (e Engine) Run(ctx context.Context, q Questions, shard, shards int) (Result, error) {
	size := func(n int) int { return (n - shard + shards - 1) / shards }
	mc := make([]string, size(len(q.MC)))
	gen := bytes.Repeat([]byte("0"), size(len(q.Gen)))
	err := each(len(q.MC), shard, shards, func(i, at int) error {
		m := q.MC[i]
		pick, p, err := e.choose(ctx, m.Q, m.Choices, m.Gold)
		hit := 0
		if pick == m.Gold {
			hit = 1
		}
		mc[at] = fmt.Sprintf("%d%d%03x", pick, hit, int(math.Round(p*4095)))
		return err
	})
	if err != nil {
		return Result{}, err
	}
	err = each(len(q.Gen), shard, shards, func(i, at int) error {
		g := q.Gen[i]
		a, err := e.answer(ctx, g.Context, g.Q)
		if Contains(a, g.Answers) {
			gen[at] = '1'
		}
		return err
	})
	return Result{MC: strings.Join(mc, ""), Gen: string(gen)}, err
}
