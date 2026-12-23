package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"sync"
	"time"
)

func (s *server) httpServer(base context.Context) *http.Server {
	srv := &http.Server{
		Handler:           s.routes(),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    16 << 10,
		BaseContext:       func(net.Listener) context.Context { return base },
		ConnState: func(_ net.Conn, state http.ConnState) {
			switch state {
			case http.StateNew:
				s.conns.Inc()
			case http.StateClosed, http.StateHijacked:
				s.conns.Dec()
			}
		},
	}
	if s.cfg.isBroken("global-write-timeout") {
		srv.WriteTimeout = 3 * time.Second
	}
	return srv
}

// serve runs until ctx ends, then shuts down in this order: readiness turns
// false, the service keeps serving while it is removed from load balancing,
// new connections are refused, requests in flight finish, stragglers are
// cancelled, background work is joined. The caller closes the broker
// connection and the pool only after serve has returned.
func (s *server) serve(ctx context.Context, ln net.Listener) error {
	// Requests must not be cancelled by the signal itself, so their base
	// context is separate from ctx.
	base, cancelRequests := context.WithCancel(context.WithoutCancel(ctx))
	defer cancelRequests()
	srv := s.httpServer(base)

	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.Serve(ln) }()

	select {
	case err := <-serveErr:
		return err
	case <-ctx.Done():
	}

	s.log.Info("shutdown: readiness is now false", "drain_delay", s.cfg.DrainDelay.String())
	s.draining.Store(true)
	time.Sleep(s.cfg.DrainDelay)
	close(s.stopping)

	wait, cancel := context.WithTimeout(context.Background(), s.cfg.ShutdownTimeout)
	defer cancel()
	err := srv.Shutdown(wait)
	<-serveErr // Serve returns as soon as Shutdown starts
	if s.cfg.isBroken("naive-shutdown") {
		return err // whatever is still running is abandoned
	}
	if err != nil {
		s.log.Warn("shutdown: cancelling requests still running")
		cancelRequests()
		// Close only after the join below, so a cancelled request can still
		// answer. The second Shutdown gives those answers time to be sent.
		defer func() {
			last, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			_ = srv.Shutdown(last)
			_ = srv.Close()
		}()
	}

	s.mu.Lock()
	s.closed = true
	s.mu.Unlock()
	if !waitFor(2*time.Second, &s.handlers, &s.books.loads) {
		return errors.Join(err, errors.New("shutdown: work still running"))
	}
	return err
}

// waitFor waits for every group, but no longer than d.
func waitFor(d time.Duration, groups ...*sync.WaitGroup) bool {
	done := make(chan struct{})
	go func() {
		defer close(done)
		for _, g := range groups {
			g.Wait()
		}
	}()
	select {
	case <-done:
		return true
	case <-time.After(d):
		return false
	}
}
