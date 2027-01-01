package eval

import (
	"context"
	"errors"
	"math"
	"os"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel/trace/noop"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/store"
)

func TestTheCommittedQuestions(t *testing.T) {
	f, err := os.Open("../../data/questions.tsv")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	qs, err := Read(f)
	if err != nil {
		t.Fatal(err)
	}
	n := map[string]int{}
	for _, q := range qs {
		n[q.Group]++
	}
	if n["name"]+n["meaning"] < 100 || n["none"] < 15 {
		t.Fatalf("too few questions: %v", n)
	}
}

func TestSearchAndAnswerAreScoredApart(t *testing.T) {
	q := Question{Group: "name", Evidence: "the  silver\nshoe", Answers: []string{"shoe"}}
	found := []store.Passage{{Text: "other"}, {Text: "only the silver shoe was left"}}
	if r := Score(q, found, "a hat", true); r.Rank != 2 || r.Right {
		t.Fatalf("good search, bad answer: %+v", r)
	}
	if r := Score(q, found[:1], "A Shoe.", true); r.Rank != 0 || !r.Right || r.Followed {
		t.Fatalf("bad search, good answer: %+v", r)
	}
	none := Question{Group: "none"}
	for answer, want := range map[string]bool{"I do not know.": false, "": false, "Seven.": true} {
		if r := Score(none, found, answer, true); r.MadeUp != want {
			t.Errorf("%q: made up %v", answer, r.MadeUp)
		}
	}
}

func report(ranks ...int) Report {
	r := Report{}
	for i, rank := range ranks {
		group := "meaning"
		if i >= 4 {
			group = "name"
		}
		r.Results = append(r.Results, Result{ID: i + 1, Group: group, Rank: rank})
	}
	return r
}

func TestAGroupThatLosesBlocksAlthoughTheTotalDoesNot(t *testing.T) {
	changes, err := Compare(report(1, 1, 1, 0, 0, 0, 0, 0), report(0, 0, 0, 0, 1, 1, 1, 0))
	if err != nil {
		t.Fatal(err)
	}
	var out strings.Builder
	blocked := Gate(&out, changes, 2)
	if len(blocked) != 1 || !strings.Contains(blocked[0], "group meaning: 3 fewer") {
		t.Fatal(blocked, out.String())
	}
	if same, _ := Compare(report(1, 0), report(1, 0)); len(Gate(&out, same, 0)) != 0 {
		t.Fatal("the same report twice is blocked")
	}
}

func TestSignTest(t *testing.T) {
	for _, c := range []struct {
		lost, gained int
		want         float64
	}{{4, 0, 0.0625}, {5, 0, 0.03125}, {0, 0, 1}, {3, 3, 0.65625}} {
		got := Change{Lost: make([]int, c.lost), Gained: make([]int, c.gained)}.P()
		if math.Abs(got-c.want) > 1e-9 {
			t.Errorf("%d lost %d gained: %v", c.lost, c.gained, got)
		}
	}
}

func TestReportsMustAskTheSameQuestions(t *testing.T) {
	if _, err := Compare(report(1), report(1, 1)); err == nil {
		t.Fatal("want an error")
	}
}

type onePassage struct{}

func (onePassage) Search(context.Context, string, string, []float32, string, bool, int) ([]store.Passage, error) {
	return []store.Passage{{Text: "a passage"}}, nil
}

type noAnswer struct{}

func (noAnswer) Embed(context.Context, []string) ([][]float32, error) { return [][]float32{{1}}, nil }
func (noAnswer) Chat(context.Context, string, string) (string, error) {
	return "", errors.New("down")
}

func TestARunWithAModelDownIsNotScored(t *testing.T) {
	s := ask.Service{Store: onePassage{}, Embedders: map[string]ask.Model{"bge": noAnswer{}}, Answerer: noAnswer{},
		Deadline: time.Second, Tracer: noop.NewTracerProvider().Tracer("")}
	qs := []Question{{ID: 1, Group: "none", Book: "oz", Text: "q"}}
	if _, err := Run(context.Background(), s, store.Index{Model: "bge"}, qs, true); err == nil {
		t.Fatal("a fallback was scored")
	}
}
