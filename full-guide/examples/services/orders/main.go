// Command orders is the Bookstore orders API with its limits written down.
//
//	orders           serve POST /orders, GET /books/{id}, GET /orders/stream
//	orders consume   log each order event, continuing its trace
package main

import (
	"context"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	log := newLogger(os.Stdout, os.Getenv("LOG_LEVEL"))
	// run returns instead of exiting, so its deferred closes always run.
	if err := run(log); err != nil {
		log.Error("exit", "error_class", errClass(err))
		os.Exit(1)
	}
	log.Info("shutdown complete")
}

func run(log *slog.Logger) error {
	cfg, err := loadConfig(os.Getenv)
	if err != nil {
		log.Error("configuration", "problem", err.Error()) // names a variable, and for BROKEN the unknown name; never a DSN or URL
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	flush, err := setupTracing(ctx)
	if err != nil {
		return err
	}
	defer func() { // runs last: the closes below may still make spans
		fctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		if err := flush(fctx); err != nil {
			log.Warn("flush spans", "error_class", errClass(err))
		}
	}()

	if len(os.Args) > 1 && os.Args[1] == "consume" {
		consume(ctx, cfg.AMQPURL, log)
		return nil
	}

	db, err := newPGStore(ctx, cfg)
	if err != nil {
		return err
	}
	defer db.Close()

	s := newServer(cfg, log, db)
	if cfg.AMQPURL != "" {
		pub := newPublisher(cfg.AMQPURL, cfg.isBroken("dial-per-publish"), s.dials.Inc)
		defer pub.Close()
		s.pub = pub
	}
	ln, err := net.Listen("tcp", cfg.Addr)
	if err != nil {
		return err
	}
	log.Info("orders listening", "addr", ln.Addr().String(), "broken", cfg.broken)
	return s.serve(ctx, ln)
}
