package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"bookstore.example/ask-books/internal/ask"
	"bookstore.example/ask-books/internal/store"
)

type noIndex struct{}

func (noIndex) Active(context.Context) (store.Index, error) { return store.Index{}, context.Canceled }

func TestTheTokenDecidesAndBadRequestsStopEarly(t *testing.T) {
	h := handler(ask.Service{}, noIndex{}, map[string]string{"t1": "north"})
	for _, c := range []struct {
		token, body string
		want        int
	}{
		{"", `{"question":"q"}`, http.StatusUnauthorized},
		{"wrong", `{"question":"q"}`, http.StatusUnauthorized},
		{"t1", `{"question":" "}`, http.StatusBadRequest},
		{"t1", `{"question":"` + strings.Repeat("x", 501) + `"}`, http.StatusBadRequest},
		{"t1", `{"question":"q","tenant":"south"}`, http.StatusServiceUnavailable},
	} {
		req := httptest.NewRequest(http.MethodPost, "/ask", strings.NewReader(c.body))
		req.Header.Set("Authorization", "Bearer "+c.token)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != c.want {
			t.Errorf("token %q body %.40s: %d, want %d", c.token, c.body, rec.Code, c.want)
		}
	}
}
