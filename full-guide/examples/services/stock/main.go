// Command stock serves a small order API whose writes stay correct. BREAK
// switches single repairs off for the lab. See README.md.
package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(log); err != nil {
		log.Error("exit", "problem", err.Error())
		os.Exit(1)
	}
}

func run(log *slog.Logger) error {
	cfg, err := loadConfig(os.Getenv)
	if err != nil {
		return err
	}
	pem, err := os.ReadFile(os.Getenv("JWT_PUBLIC_KEY_FILE"))
	if err != nil {
		return errors.New("JWT_PUBLIC_KEY_FILE cannot be read")
	}
	auth, err := newVerifier(pem)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	db, err := openPool(ctx, cfg)
	if err != nil {
		return errors.New("DB_DSN is not valid") // the DSN can hold a password
	}
	defer db.Close()

	srv := &http.Server{
		Addr: cfg.Addr, Handler: newServer(cfg, log, db, auth).routes(),
		ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 5 * time.Second,
		WriteTimeout: 10 * time.Second, IdleTimeout: time.Minute,
	}
	drained := make(chan struct{})
	go func() {
		defer close(drained)
		<-ctx.Done()
		sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(sctx) // the full drain sequence is in chapter 20.01
	}()
	log.Info("stock listening", "addr", cfg.Addr, "strategy", cfg.Strategy, "break", cfg.broken)
	if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	<-drained // ListenAndServe returns as soon as Shutdown starts
	return nil
}
