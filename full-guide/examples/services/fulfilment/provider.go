package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"
)

// The provider stands for the warehouse, the payment company and the carrier.
// It remembers every call per order, so that the lab counts what really
// happened and does not trust the program under test.
const (
	opReserve = "reserve"
	opRelease = "release"
	opFraud   = "fraud"
	opCharge  = "charge"
	opRefund  = "refund"
	opShip    = "ship"
	opUnship  = "unship"
	opFinish  = "finish"
	opAlert   = "alert"
)

// The ways a card can behave.
const (
	cardOK          = "ok"
	cardDeclined    = "declined"
	cardFlaky       = "flaky"        // unavailable twice, then fine
	cardLostReply   = "lost-reply"   // charged, but the first answer is an error
	cardHang        = "hang"         // the first charge request gets no answer in time
	cardRefundFails = "refund-fails" // until somebody repairs it
)

type request struct{ Order, Card string }

type record struct {
	requests map[string]int // how often each operation was asked for
	done     map[string]int // how often it took effect
	keys     map[string]bool
}

type provider struct {
	latency time.Duration
	hang    time.Duration

	mu       sync.Mutex
	orders   map[string]*record
	repaired bool
}

func newProvider(latency, hang time.Duration) *provider {
	return &provider{latency: latency, hang: hang, orders: map[string]*record{}}
}

// apply records one request and returns the HTTP status to answer with, and how
// long to wait before answering.
func (p *provider) apply(op, key string, r request) (int, time.Duration) {
	p.mu.Lock()
	defer p.mu.Unlock()
	rec := p.orders[r.Order]
	if rec == nil {
		rec = &record{requests: map[string]int{}, done: map[string]int{}, keys: map[string]bool{}}
		p.orders[r.Order] = rec
	}
	rec.requests[op]++
	n := rec.requests[op]

	if op == opCharge {
		switch {
		case r.Card == cardDeclined:
			return http.StatusPaymentRequired, p.latency
		case r.Card == cardFlaky && n <= 2:
			return http.StatusServiceUnavailable, p.latency
		case r.Card == cardHang && n == 1:
			return http.StatusGatewayTimeout, p.hang
		}
	}
	if op == opRefund && r.Card == cardRefundFails && !p.repaired {
		return http.StatusServiceUnavailable, p.latency
	}
	// A key seen before answers the same and does nothing.
	if key != "" && rec.keys[key] {
		return http.StatusOK, p.latency
	}
	switch {
	case op == opRefund && rec.done[opCharge] == 0,
		op == opRelease && rec.done[opReserve] == 0,
		op == opUnship && rec.done[opShip] == 0:
		// Nothing to undo. The key is not kept: the step may still arrive.
		return http.StatusOK, p.latency
	}
	if key != "" {
		rec.keys[key] = true
	}
	rec.done[op]++
	if op == opCharge && r.Card == cardLostReply && n == 1 {
		return http.StatusInternalServerError, p.latency
	}
	return http.StatusOK, p.latency
}

// Summary is what the lab reads after each part.
type Summary struct {
	Orders, Reserved, Charged, Finished, Refunded, Released int
	ChargedNotFinished, StockHeld, ChargedTwice             int
	ChargeRequests, Alerts                                  int
}

func (p *provider) summary(prefix string) (s Summary, stuck []string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for id, r := range p.orders {
		if !strings.HasPrefix(id, prefix) {
			continue
		}
		s.Orders++
		s.Reserved += min(r.done[opReserve], 1)
		s.Charged += r.done[opCharge]
		s.Finished += min(r.done[opFinish], 1)
		s.Refunded += r.done[opRefund]
		s.Released += min(r.done[opRelease], 1)
		s.ChargeRequests += r.requests[opCharge]
		s.Alerts += r.done[opAlert]
		if r.done[opCharge] > 0 && r.done[opFinish] == 0 && r.done[opRefund] == 0 {
			s.ChargedNotFinished++
			stuck = append(stuck, id)
		}
		if r.done[opReserve] > 0 && r.done[opFinish] == 0 && r.done[opRelease] == 0 {
			s.StockHeld++
		}
		if r.done[opCharge] > 1 {
			s.ChargedTwice++
		}
	}
	sort.Strings(stuck)
	return s, stuck
}

// calls lists one order's counters, as "effects/requests".
func (p *provider) calls(id string) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	r := p.orders[id]
	if r == nil {
		return id + ": no calls"
	}
	out := id + ":"
	for _, op := range []string{opReserve, opFraud, opCharge, opShip, opFinish, opUnship, opRefund, opRelease, opAlert} {
		if r.requests[op] > 0 {
			out += fmt.Sprintf(" %s=%d/%d", op, r.done[op], r.requests[op])
		}
	}
	return out
}

func (p *provider) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /{op}", func(w http.ResponseWriter, req *http.Request) {
		var r request
		if err := json.NewDecoder(io.LimitReader(req.Body, 1<<16)).Decode(&r); err != nil || r.Order == "" {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		status, wait := p.apply(req.PathValue("op"), req.Header.Get("Idempotency-Key"), r)
		// The effect is already recorded. A caller that gives up now does not
		// undo it.
		select {
		case <-time.After(wait):
		case <-req.Context().Done():
		}
		w.WriteHeader(status)
		fmt.Fprintln(w, http.StatusText(status))
	})
	mux.HandleFunc("POST /repair", func(w http.ResponseWriter, _ *http.Request) {
		p.mu.Lock()
		defer p.mu.Unlock()
		p.repaired = true
	})
	// forget drops one order's keys, as a provider does after some hours.
	mux.HandleFunc("POST /forget/{id}", func(_ http.ResponseWriter, req *http.Request) {
		p.mu.Lock()
		defer p.mu.Unlock()
		if r := p.orders[req.PathValue("id")]; r != nil {
			r.keys = map[string]bool{}
		}
	})
	mux.HandleFunc("GET /summary", func(w http.ResponseWriter, req *http.Request) {
		s, stuck := p.summary(req.URL.Query().Get("prefix"))
		fmt.Fprintf(w, "orders=%d reserved=%d charges=%d charge_requests=%d finished=%d refunds=%d released=%d\n",
			s.Orders, s.Reserved, s.Charged, s.ChargeRequests, s.Finished, s.Refunded, s.Released)
		fmt.Fprintf(w, "charged_not_finished=%d stock_held=%d charged_twice=%d alerts=%d\n",
			s.ChargedNotFinished, s.StockHeld, s.ChargedTwice, s.Alerts)
		if len(stuck) > 0 {
			fmt.Fprintf(w, "first stuck: %s\n", strings.Join(stuck[:min(3, len(stuck))], " "))
		}
	})
	mux.HandleFunc("GET /calls/{id}", func(w http.ResponseWriter, req *http.Request) {
		fmt.Fprintln(w, p.calls(req.PathValue("id")))
	})
	return mux
}
