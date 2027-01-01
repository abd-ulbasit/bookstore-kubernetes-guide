package main

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"

	"go.temporal.io/sdk/temporal"
	"go.temporal.io/sdk/testsuite"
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
	var app *temporal.ApplicationError
	if !errors.As(err, &app) || !app.NonRetryable() {
		t.Fatalf("a declined card would be retried: %v", err)
	}
}

// The alert goes to the same provider that fails the refund. A provider that is
// down at attempt 5 must not swallow it.
func TestAlertIsSentAgainUntilItArrives(t *testing.T) {
	p := newProvider(0, 0)
	h := p.handler()
	var refunds atomic.Int32
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/"+opRefund {
			if refunds.Add(1) == alertAfter+2 {
				h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, "/repair", nil))
			}
		}
		down := refunds.Load() <= alertAfter
		if down && (r.URL.Path == "/"+opRefund || r.URL.Path == "/"+opAlert) {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		h.ServeHTTP(w, r)
	}))
	defer s.Close()
	var suite testsuite.WorkflowTestSuite
	env := suite.NewTestWorkflowEnvironment()
	env.RegisterActivity(activities(s.URL, false))
	env.ExecuteWorkflow(Flow{V1}.Order, Input{ID: "o-1", Card: cardRefundFails})
	appError(t, env.GetWorkflowError(), errNeverSent)
	if got, _ := p.summary("o-"); got.Refunded != 1 || got.Alerts != 1 {
		t.Fatalf("refunds = %d, alerts = %d, want 1 and 1", got.Refunded, got.Alerts)
	}
}
