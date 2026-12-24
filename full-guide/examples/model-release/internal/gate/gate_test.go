package gate

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

var margins = v1.Margins{Accuracy: 30, GoldProbability: 20, Contains: 30, Agreement: 950}

// make100 builds a result of 100 questions: the first right are answered
// correctly (option 0), with probability p, and holds short answers are right.
func make100(right int, p string, holds int) Result {
	return Result{
		MC:  strings.Repeat("01"+p, right) + strings.Repeat("10"+p, 100-right),
		Gen: strings.Repeat("1", holds) + strings.Repeat("0", 100-holds),
	}
}

func TestCompareRules(t *testing.T) {
	base := make100(60, "800", 50)
	for _, c := range []struct {
		name string
		cand Result
		same bool
		why  string
	}{
		{"the same result", base, true, ""},
		{"exactly the margin passes", make100(57, "800", 47), false, ""},
		{"accuracy", make100(56, "800", 50), false, "WorseAccuracy"},
		{"probability", make100(60, "700", 50), false, "WorseProbability"},
		{"short answers", make100(60, "800", 46), false, "WorseAnswers"},
		{"a better model passes", make100(70, "800", 60), false, ""},
		{"a better model is not the same model", make100(70, "800", 60), true, "NotTheSameModel"},
	} {
		s, why, err := Compare(base, c.cand, margins, c.same)
		if err != nil || why != c.why || s.Pass != (c.why == "") {
			t.Errorf("%s: %q %+v %v, want %q", c.name, why, s, err, c.why)
		}
	}
	if _, _, err := Compare(base, Result{MC: base.MC[mcWidth:], Gen: base.Gen}, margins, false); err == nil {
		t.Error("results over different questions were compared")
	}
}

func TestMergeKeepsQuestionOrderAndRefusesAGap(t *testing.T) {
	shard := func(mc, gen string) string {
		b, _ := json.Marshal(Result{MC: mc, Gen: gen})
		return string(b)
	}
	r, err := Merge([]string{shard("01aaa21ccc", "10"), shard("10bbb", "0")})
	if err != nil || r.MC != "01aaa10bbb21ccc" || r.Gen != "100" {
		t.Fatalf("%+v %v", r, err)
	}
	if _, err := Merge([]string{shard("01aaa", "1"), shard("10bbb20ccc30ddd", "011")}); err == nil {
		t.Fatal("a short shard was accepted")
	}
	if _, err := Merge([]string{shard("01aaa", "1"), ""}); err == nil {
		t.Fatal("an empty shard was accepted")
	}
}

func TestContains(t *testing.T) {
	right := []string{"The Eiffel Tower"}
	if !Contains("It is the Eiffel  tower.", right) || Contains("Eiffel", right) || Contains("towers", []string{"tower"}) {
		t.Fatal("word matching is wrong")
	}
}

func TestCheckFile(t *testing.T) {
	p := filepath.Join(t.TempDir(), "m")
	if err := os.WriteFile(p, []byte("abc"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := CheckFile(p, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"); err != nil {
		t.Fatal(err)
	}
	if err := CheckFile(p, strings.Repeat("0", 64)); !errors.Is(err, ErrMismatch) {
		t.Fatalf("a wrong digest: %v", err)
	}
	// A missing file is not a mismatch: the Job tries it again.
	if err := CheckFile(p+".gone", strings.Repeat("0", 64)); err == nil || errors.Is(err, ErrMismatch) {
		t.Fatalf("a missing file: %v", err)
	}
}

// A stand-in engine that likes the longest choice and answers with the passage.
func fakeEngine(t *testing.T) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var in map[string]any
		_ = json.NewDecoder(r.Body).Decode(&in)
		out := any(map[string]any{})
		switch r.URL.Path {
		case "/apply-template":
			out = map[string]any{"prompt": "P"}
		case "/tokenize":
			var ids []int
			for _, c := range in["content"].(string) {
				ids = append(ids, int(c))
			}
			out = map[string]any{"tokens": ids}
		case "/completion":
			var ids []int
			var probs []map[string]float64
			for _, f := range strings.Fields(strings.TrimPrefix(in["grammar"].(string), "root ::=")) {
				var id int
				_, _ = fmt.Sscanf(f, "<[%d]>", &id)
				ids = append(ids, id)
				probs = append(probs, map[string]float64{"logprob": -1})
			}
			out = map[string]any{"tokens": ids, "completion_probabilities": probs}
		case "/v1/chat/completions":
			text := in["messages"].([]any)[0].(map[string]any)["content"].(string)
			out = map[string]any{"choices": []any{map[string]any{"message": map[string]any{"content": text}}}}
		}
		if err := json.NewEncoder(w).Encode(out); err != nil {
			t.Error(err)
		}
	}))
}

func TestShardsAddUpToTheWholeSet(t *testing.T) {
	srv := fakeEngine(t)
	defer srv.Close()
	var q Questions
	set := `{"mc":[{"q":"a","choices":["xx","x"],"gold":1},{"q":"b","choices":["x","xx"],"gold":0},{"q":"c","choices":["x","xx"],"gold":0}],
	 "gen":[{"context":"Paris","q":"w","answers":["paris"]},{"context":"Rome","q":"w","answers":["oslo"]},{"context":"Oslo","q":"w","answers":["oslo"]}]}`
	if err := json.Unmarshal([]byte(set), &q); err != nil {
		t.Fatal(err)
	}
	for _, raw := range []bool{false, true} {
		e := Engine{URL: srv.URL, Raw: raw}
		whole, err := e.Run(context.Background(), q, 0, 1)
		if err != nil {
			t.Fatal(err)
		}
		var shards []string
		for i := range 2 {
			r, err := e.Run(context.Background(), q, i, 2)
			if err != nil {
				t.Fatal(err)
			}
			b, _ := json.Marshal(r)
			shards = append(shards, string(b))
		}
		merged, err := Merge(shards)
		if err != nil || merged != whole || whole.Gen != "101" {
			t.Fatalf("raw=%v: whole %+v merged %+v %v", raw, whole, merged, err)
		}
	}
}
