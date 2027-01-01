package main

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"sync"
	"time"
)

// naive is the same process as one function in a service, with no engine. What
// it has done and what it is waiting for live only in its memory.
type naive struct {
	a       *Activities
	mu      sync.Mutex
	waiting map[string]chan struct{}
}

func (n *naive) process(ctx context.Context, in Input, shipped <-chan struct{}) {
	for _, step := range []func(context.Context, Input) error{n.a.ReserveStock, n.a.ChargeCard, n.a.BookShipment} {
		if err := step(ctx, in); err != nil {
			slog.Error("order failed", "order", in.ID, "error", err)
			return
		}
	}
	select {
	case <-shipped:
	case <-time.After(defaultShip):
		return
	}
	if err := n.a.Finish(ctx, in); err != nil {
		slog.Error("finish failed", "order", in.ID, "error", err)
	}
}

func (n *naive) handler(ctx context.Context) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /orders", func(w http.ResponseWriter, req *http.Request) {
		var in Input
		if err := json.NewDecoder(io.LimitReader(req.Body, 1<<16)).Decode(&in); err != nil || in.ID == "" {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		ch := make(chan struct{}, 1)
		n.mu.Lock()
		n.waiting[in.ID] = ch
		n.mu.Unlock()
		go n.process(ctx, in, ch)
		w.WriteHeader(http.StatusAccepted)
	})
	mux.HandleFunc("POST /shipped/{id}", func(w http.ResponseWriter, req *http.Request) {
		n.mu.Lock()
		ch := n.waiting[req.PathValue("id")]
		n.mu.Unlock()
		if ch == nil {
			http.Error(w, "never heard of this order", http.StatusNotFound)
			return
		}
		select {
		case ch <- struct{}{}:
		default:
		}
	})
	return mux
}
