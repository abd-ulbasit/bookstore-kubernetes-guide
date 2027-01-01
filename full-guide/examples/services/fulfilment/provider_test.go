package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestAKeyMakesASecondChargeHarmless(t *testing.T) {
	for _, tc := range []struct {
		name  string
		noKey bool
		want  int
	}{{"with a key", false, 1}, {"without", true, 2}} {
		p := newProvider(0, 0)
		s := httptest.NewServer(p.handler())
		defer s.Close()
		a := activities(s.URL, tc.noKey)
		in := Input{ID: "o-1", Card: cardLostReply}
		if err := a.ChargeCard(t.Context(), in); err == nil {
			t.Fatalf("%s: the first reply should be lost", tc.name)
		}
		if err := a.ChargeCard(t.Context(), in); err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if got, _ := p.summary("o-"); got.Charged != tc.want {
			t.Fatalf("%s: %d charges, want %d", tc.name, got.Charged, tc.want)
		}
	}
}

func TestAnUndoOfNothingDoesNothingAndDoesNotBlockTheNext(t *testing.T) {
	p := newProvider(0, 0)
	r := request{Order: "o-1", Card: cardOK}
	p.apply(opRefund, "o-1/refund", r)
	p.apply(opCharge, "o-1/charge", r)
	p.apply(opRefund, "o-1/refund", r)
	if got, _ := p.summary("o-"); got.Refunded != 1 {
		t.Fatalf("refunds = %d, want 1", got.Refunded)
	}
}

func TestDeclinedIsNotRetryable(t *testing.T) {
	s := httptest.NewServer(newProvider(0, 0).handler())
	defer s.Close()
	err := (&Activities{Provider: s.URL, HTTP: http.DefaultClient}).ChargeCard(t.Context(), Input{ID: "o-1", Card: cardDeclined})
	appError(t, err, errDeclined)
}
