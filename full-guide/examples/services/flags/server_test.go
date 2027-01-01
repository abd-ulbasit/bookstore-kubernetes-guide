package books

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/prometheus/client_golang/prometheus"
)

func get(t *testing.T, h http.Handler, path, user string) (int, Response) {
	t.Helper()
	r := httptest.NewRequest(http.MethodGet, path, nil)
	r.Header.Set("X-User-ID", user)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	var body Response
	raw, _ := io.ReadAll(w.Result().Body)
	_ = json.Unmarshal(raw, &body)
	return w.Code, body
}

func TestSearchAndMetrics(t *testing.T) {
	reg := prometheus.NewRegistry()
	f := load(t, `{"if":[{"==":[{"var":"targetingKey"},"tester"]},"on","off"]}`)
	f.client.AddHooks(NewEvaluationMetrics(reg))
	h := NewServer(f, reg, Options{}).Handler(reg)

	if code, body := get(t, h, "/search?q=go", "someone"); code != 200 || body.FoundBy != "old" || body.RankedBy != "old" {
		t.Errorf("got %d %+v", code, body)
	}
	if code, body := get(t, h, "/search?q=python+3", "tester"); code != 500 || body.FoundBy != "new" {
		t.Errorf("fault: got %d %+v", code, body)
	}
	_, _ = get(t, h, "/healthz", "")

	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	for _, want := range []string{
		`books_search_total{engine="new",outcome="error"} 1`,
		`books_search_total{engine="old",outcome="ok"} 1`,
		`feature_flag_evaluations_total{error_code="",flag="search-new-engine",reason="TARGETING_MATCH",variant="on"} 1`,
		// A second read of the flag in one request makes this 2.
		`feature_flag_evaluations_total{error_code="",flag="search-new-engine",reason="TARGETING_MATCH",variant="off"} 1`,
		`feature_flag_evaluations_total{error_code="",flag="search-enabled",reason="STATIC",variant="on"} 2`,
	} {
		if !strings.Contains(w.Body.String(), want) {
			t.Errorf("metrics lack %s", want)
		}
	}
}

// With no flags at all, the kill switch gives the code's default. A default of
// false, the wrong way round, switches search off.
func TestKillSwitchDefault(t *testing.T) {
	for _, c := range []struct {
		killDefault bool
		want        int
	}{{true, http.StatusOK}, {false, http.StatusServiceUnavailable}} {
		f := NewFlags(emptyClient(t), c.killDefault)
		h := NewServer(f, prometheus.NewRegistry(), Options{}).Handler(nil)
		if code, _ := get(t, h, "/search?q=go", "u"); code != c.want {
			t.Errorf("default %v: got %d, want %d", c.killDefault, code, c.want)
		}
	}
}
