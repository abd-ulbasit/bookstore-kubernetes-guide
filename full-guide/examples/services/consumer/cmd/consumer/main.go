// Command consumer is the order pipeline of chapter 20.07.
//
//	consumer consume | produce | lag | replay
//
// PostgreSQL is configured with the usual PG* environment variables.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"maps"
	"net/http"
	"os"
	"os/signal"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/bookstore-platform/consumer"
)

func main() {
	if len(os.Args) < 2 {
		log.Fatal("usage: consumer consume|produce|lag|replay [flags]")
	}
	// SIGTERM is what Kubernetes and docker stop send.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	if err := run(ctx, os.Args[1], os.Args[2:]); err != nil {
		log.Fatal(err)
	}
}

func run(ctx context.Context, command string, args []string) error {
	fs := flag.NewFlagSet(command, flag.ExitOnError)
	broker := fs.String("broker", "p20-07-kafka:9092", "Kafka bootstrap address")
	topic := fs.String("topic", "orders", "topic")
	group := fs.String("group", "payments", "consumer group")
	dlq := fs.String("dlq", "orders.dlq", "dead letter topic")
	brokers := func() []string { return []string{*broker} }

	switch command {
	case "consume":
		c := consumer.Config{Policy: consumer.Policy{}}
		h := consumer.Handler{}
		fs.IntVar(&c.Workers, "workers", 1, "workers; records of one key share a worker")
		fs.IntVar(&c.MaxRecords, "max-records", 100, "records per poll")
		fs.DurationVar(&c.RebalanceTimeout, "rebalance-timeout", time.Minute, "longest a batch may hold up a rebalance")
		fs.DurationVar(&c.Drain, "drain", 10*time.Second, "time for work in flight after SIGTERM")
		fs.BoolVar(&c.NextGen, "next-gen", false, "use the KIP-848 group protocol")
		fs.BoolVar(&c.PauseWhenDown, "pause-when-down", true, "pause, not dead-letter, when the database is down")
		fs.IntVar(&c.Policy.Attempts, "attempts", 3, "attempts per message; 0 is for ever")
		fs.DurationVar(&c.Policy.Base, "backoff", 200*time.Millisecond, "first wait between attempts")
		fs.DurationVar(&c.Policy.Cap, "backoff-cap", 2*time.Second, "longest wait between attempts")
		fs.DurationVar(&c.Policy.Timeout, "timeout", 5*time.Second, "deadline of one attempt")
		fs.StringVar(&c.Retry.Topic, "retry-topic", "", "delayed retry topic (the rebuild exercise)")
		fs.DurationVar(&c.Retry.Delay, "retry-delay", 5*time.Second, "delay before a retry round")
		fs.IntVar(&c.Retry.Rounds, "retry-rounds", 3, "rounds through the retry topic")
		schema := fs.Int("release", 2, "consumer release whose schema to enforce; 0 decodes leniently")
		fs.DurationVar(&h.Work, "work", 0, "simulated time of the call each message makes")
		fs.StringVar(&h.Member, "member", "consumer", "name in work_log")
		listen := fs.String("metrics", ":9100", "address of /metrics")
		_ = fs.Parse(args)
		c.Brokers, c.Topic, c.Group, c.DeadLetterTopic = brokers(), *topic, *group, *dlq
		var err error
		if h.Decoder, err = consumer.NewDecoder(*schema); err != nil {
			return err
		}
		db, err := pgxpool.New(ctx, "")
		if err != nil {
			return err
		}
		defer db.Close()
		h.DB = db
		serve(*listen, consumer.Metrics)
		return consumer.Run(ctx, c, h)
	case "produce":
		var l consumer.Load
		fs.IntVar(&l.Count, "n", 100, "events")
		fs.IntVar(&l.Keys, "keys", 1000, "distinct customers")
		fs.Float64Var(&l.HotShare, "hot", 0, "share of events for the one hot customer")
		fs.IntVar(&l.Release, "release", 1, "producer release")
		fs.IntVar(&l.Rate, "rate", 0, "events a second; 0 is as fast as possible")
		fs.StringVar(&l.Prefix, "prefix", "ev", "event id prefix")
		fs.StringVar(&l.Customer, "customer", "", "send every event to this customer")
		_ = fs.Parse(args)
		parts, err := consumer.Produce(ctx, brokers(), *topic, l)
		for _, p := range slices.Sorted(maps.Keys(parts)) {
			fmt.Printf("partition %d: %d events\n", p, parts[p])
		}
		return err
	case "lag":
		listen := fs.String("listen", "", "serve /metrics here instead of printing once")
		_ = fs.Parse(args)
		if *listen == "" {
			lags, err := consumer.Lag(ctx, brokers(), *group, *topic)
			if err != nil {
				return err
			}
			consumer.PrintLag(os.Stdout, lags)
			return nil
		}
		serve(*listen, func(w http.ResponseWriter, r *http.Request) {
			lags, err := consumer.Lag(r.Context(), brokers(), *group, *topic)
			if err != nil {
				http.Error(w, "lag is not available", http.StatusServiceUnavailable)
				return
			}
			consumer.LagMetrics(w, lags)
		})
		<-ctx.Done()
		return nil
	case "replay":
		rate := fs.Int("rate", 5, "letters a second")
		dry := fs.Bool("dry-run", true, "only list what would be replayed")
		sources := fs.String("sources", os.Getenv("REPLAY_SOURCES"), "topics a replay may write to, comma separated")
		_ = fs.Parse(args)
		return consumer.Replay(ctx, os.Stdout, brokers(), *dlq, *group+"-replay", strings.Split(*sources, ","), *rate, *dry)
	}
	return errors.New("unknown command " + command)
}

func serve(addr string, metrics http.HandlerFunc) {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /metrics", metrics)
	srv := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		if err := srv.ListenAndServe(); err != nil {
			log.Printf("metrics: %v", err)
		}
	}()
}
