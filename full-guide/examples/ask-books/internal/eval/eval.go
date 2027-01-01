// Package eval scores a retrieval service against questions with known
// answers, and compares two such scores question by question.
package eval

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"math"
	"slices"
	"strings"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/split"
	"bookstore.example/ask-books/internal/store"
)

// Question has the passage that answers it as a quote from the book, not as a
// passage number: it stays true when the book is cut differently.
type Question struct {
	ID       int
	Group    string // "name", "meaning" or "none" (the books do not answer it)
	Book     string
	Text     string
	Evidence string
	Answers  []string
}

// Tenant says whose shelf a book is on.
func Tenant(book string) string {
	if book == "beagle" {
		return "north"
	}
	return "south"
}

// Read parses the tab-separated question file.
func Read(r io.Reader) ([]Question, error) {
	var qs []Question
	lines := bufio.NewScanner(r)
	for lines.Scan() {
		if line := lines.Text(); line != "" && !strings.HasPrefix(line, "#") {
			f := strings.Split(line, "\t")
			for len(f) < 5 {
				f = append(f, "")
			}
			if f[0] != "none" && (f[3] == "" || f[4] == "") {
				return nil, fmt.Errorf("question %d has no evidence or no answer", len(qs)+1)
			}
			qs = append(qs, Question{len(qs) + 1, f[0], f[1], f[2], f[3], strings.Split(f[4], ";")})
		}
	}
	return qs, lines.Err()
}

// Result is one question under one configuration.
type Result struct {
	ID    int    `json:"id"`
	Group string `json:"group"`
	// Rank of the first passage holding the evidence, 0 for none of them.
	Rank int      `json:"rank"`
	Docs []string `json:"docs"`
	// The rest is filled only when answers were asked for.
	Answer   string `json:"answer,omitempty"`
	Right    bool   `json:"right,omitempty"`
	Followed bool   `json:"followed,omitempty"` // right, and a passage it read says so
	MadeUp   bool   `json:"made_up,omitempty"`  // answered what the books do not
}

// Report is what one run of the gate saw.
type Report struct {
	Index   string   `json:"index"`
	Prompt  string   `json:"prompt"`
	Hybrid  bool     `json:"hybrid"`
	Answers bool     `json:"answers"`
	Results []Result `json:"results"`
}

// Score judges the passages and the answer to one question, and keeps the two
// judgements apart. The answer check looks for a string, even inside another
// word: crude, repeatable, and wrong when a right answer uses other words.
func Score(q Question, found []store.Passage, answer string, answered bool) Result {
	r := Result{ID: q.ID, Group: q.Group}
	read := ""
	for i, p := range found {
		r.Docs = append(r.Docs, p.Doc)
		if r.Rank == 0 && q.Evidence != "" && strings.Contains(split.Normalise(p.Text), split.Normalise(q.Evidence)) {
			r.Rank = i + 1
		}
		if i < ask.Read {
			read += " " + p.Text
		}
	}
	if !answered {
		return r
	}
	r.Answer = answer
	// An empty answer is a model that failed, not one that refused.
	refused := answer == "" || strings.Contains(strings.ToLower(answer), "do not know")
	if q.Group == "none" {
		r.MadeUp = !refused
		return r
	}
	for _, key := range q.Answers {
		if has(answer, key) {
			r.Right = true
			r.Followed = r.Followed || has(read, key)
		}
	}
	return r
}

func has(text, key string) bool { return strings.Contains(strings.ToLower(text), strings.ToLower(key)) }

// Run asks every question. With answers false only the search runs.
func Run(ctx context.Context, s ask.Service, index store.Index, qs []Question, answers bool) (Report, error) {
	report := Report{Index: index.Name, Prompt: s.Prompt.Version, Hybrid: s.Hybrid, Answers: answers}
	for _, q := range qs {
		var found []store.Passage
		var answer, degraded string
		var err error
		if answers {
			var r ask.Response
			r, err = s.Ask(ctx, Tenant(q.Book), index, q.Text)
			found, answer, degraded = r.Passages, r.Answer, r.Degraded
		} else {
			found, degraded, err = s.Find(ctx, Tenant(q.Book), index, q.Text)
		}
		// A gate that scores a fallback would pass or block the wrong thing.
		if err == nil && degraded != "" {
			err = fmt.Errorf("degraded: %s", degraded)
		}
		if err != nil {
			return report, fmt.Errorf("question %d: %w", q.ID, err)
		}
		report.Results = append(report.Results, Score(q, found, answer, answers))
	}
	return report, nil
}

// Change counts, for one measure in one group, the questions that moved.
type Change struct {
	Measure, Group string
	Old, New, Of   int
	Lost, Gained   []int
}

// P is the chance of at least this many losses among the questions that moved,
// if a loss and a gain were equally likely (the one-sided sign test).
func (c Change) P() float64 {
	n, k := len(c.Lost)+len(c.Gained), len(c.Lost)
	p, term := 0.0, math.Pow(0.5, float64(n)) // term is C(n,i)/2^n, from i=0
	for i := 0; i <= n; i++ {
		if i >= k {
			p += term
		}
		term = term * float64(n-i) / float64(i+1)
	}
	return p
}

// Compare lines two reports up question by question. A total hides a change
// that helps one group and hurts another, so each group stands alone.
func Compare(old, new Report) ([]Change, error) {
	if len(old.Results) != len(new.Results) {
		return nil, fmt.Errorf("%d questions against %d", len(old.Results), len(new.Results))
	}
	measures := []struct {
		name, groups string
		good         func(Result) bool
	}{
		{"found in 5", "name meaning", func(r Result) bool { return r.Rank > 0 }},
		{"found first", "name meaning", func(r Result) bool { return r.Rank == 1 }},
		{"answer right", "name meaning", func(r Result) bool { return r.Right }},
		{"nothing made up", "none", func(r Result) bool { return !r.MadeUp }},
	}
	var changes []Change
	for _, m := range measures {
		if !(old.Answers && new.Answers) && (m.name == "answer right" || m.name == "nothing made up") {
			continue
		}
		for _, group := range strings.Fields(m.groups) {
			c := Change{Measure: m.name, Group: group}
			for i, a := range old.Results {
				b := new.Results[i]
				if a.ID != b.ID {
					return nil, fmt.Errorf("the reports ask different questions")
				}
				if a.Group != group {
					continue
				}
				was, is := m.good(a), m.good(b)
				c.Of++
				if was {
					c.Old++
				}
				if is {
					c.New++
				}
				switch {
				case was && !is:
					c.Lost = append(c.Lost, a.ID)
				case is && !was:
					c.Gained = append(c.Gained, a.ID)
				}
			}
			if c.Of > 0 {
				changes = append(changes, c)
			}
		}
	}
	return changes, nil
}

// Gate prints the changes and returns the reasons to block: a group that lost
// more questions, net, than maxNet. It is a margin and not a significance
// test: a gate that waits for proof lets small losses pile up.
func Gate(w io.Writer, changes []Change, maxNet int) (blocked []string) {
	fmt.Fprintf(w, "%-16s %-8s %9s %9s %5s %6s %6s\n", "measure", "group", "old", "new", "lost", "gained", "p")
	for _, c := range changes {
		fmt.Fprintf(w, "%-16s %-8s %9s %9s %5d %6d %6.3f\n", c.Measure, c.Group,
			fmt.Sprintf("%d/%d", c.Old, c.Of), fmt.Sprintf("%d/%d", c.New, c.Of), len(c.Lost), len(c.Gained), c.P())
		// "found first" is shown and does not block: the model reads three.
		if net := len(c.Lost) - len(c.Gained); net > maxNet && c.Measure != "found first" {
			lost := slices.Clone(c.Lost)
			blocked = append(blocked, fmt.Sprintf("%s, group %s: %d fewer (lost %v)", c.Measure, c.Group, net, lost))
		}
	}
	return blocked
}
