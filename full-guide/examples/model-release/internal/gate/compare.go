package gate

import (
	"fmt"
	"math"
	"math/rand/v2"
	"slices"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

// Totals are one model's scores.
type Totals struct {
	N, Right       int // multiple choice
	GoldProb       float64
	Answers, Holds int // short answers
}

// Score adds up a result.
func Score(r Result) Totals {
	t := Totals{N: len(r.MC) / mcWidth, Answers: len(r.Gen)}
	for i := range t.N {
		_, hit, p := r.question(i)
		if hit {
			t.Right++
		}
		t.GoldProb += p / float64(t.N)
	}
	for _, c := range r.Gen {
		if c == '1' {
			t.Holds++
		}
	}
	return t
}

// Compare applies the rules to the candidate c against the running release b,
// question by question on the same set. A score on its own says little: it
// moves more with the questions picked than with most damage.
func Compare(b, c Result, m v1.Margins, sameModel bool) (v1.Scores, string, error) {
	if len(b.MC) != len(c.MC) || len(b.Gen) != len(c.Gen) || len(c.MC) < mcWidth || len(c.MC)%mcWidth != 0 || len(c.Gen) == 0 {
		return v1.Scores{}, "", fmt.Errorf("the two results do not cover the same questions")
	}
	bt, ct := Score(b), Score(c)
	same := 0
	for i := range bt.N {
		x, _, _ := b.question(i)
		y, _, _ := c.question(i)
		if x == y {
			same++
		}
	}
	mille := func(x float64) int { return int(math.Round(1000 * x)) }
	s := v1.Scores{
		AccuracyDrop: mille(float64(bt.Right-ct.Right) / float64(bt.N)),
		GoldProbDrop: mille(bt.GoldProb - ct.GoldProb),
		ContainsDrop: mille(float64(bt.Holds-ct.Holds) / float64(bt.Answers)),
		Agreement:    same * 1000 / bt.N,
	}
	// Counts are compared as integers, so a drop of exactly the margin passes.
	why := ""
	switch {
	case (bt.Right-ct.Right)*1000 > m.Accuracy*bt.N:
		why = "WorseAccuracy"
	case bt.GoldProb-ct.GoldProb > float64(m.GoldProbability)/1000:
		why = "WorseProbability"
	case (bt.Holds-ct.Holds)*1000 > m.Contains*bt.Answers:
		why = "WorseAnswers"
	case sameModel && same*1000 < m.Agreement*bt.N:
		why = "NotTheSameModel"
	}
	s.Pass = why == ""
	return s, why, nil
}

// Spread draws n questions at random, many times, and returns the range that
// holds 95 percent of the accuracies: how far one model's score moves with the
// questions that were picked.
func Spread(r Result, n int) (lo, hi float64) {
	rng := rand.New(rand.NewPCG(1227, uint64(n)))
	total := len(r.MC) / mcWidth
	got := make([]float64, 2000)
	for i := range got {
		hit := 0
		for range n {
			if _, ok, _ := r.question(rng.IntN(total)); ok {
				hit++
			}
		}
		got[i] = float64(hit) / float64(n)
	}
	slices.Sort(got)
	return got[len(got)*25/1000], got[len(got)*975/1000]
}
