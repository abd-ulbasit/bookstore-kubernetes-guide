package consumer

// These tests run the code that uses the header rules and the pause, against
// franz-go's in-process broker. They need no container.

import (
	"context"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kfake"
	"github.com/twmb/franz-go/pkg/kgo"
)

func fakeBroker(t *testing.T) ([]string, *kgo.Client) {
	t.Helper()
	cluster, err := kfake.NewCluster(kfake.NumBrokers(1), kfake.SeedTopics(1, "orders", "payouts", "orders.dlq"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(cluster.Close)
	client, err := kgo.NewClient(kgo.SeedBrokers(cluster.ListenAddrs()...))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(client.Close)
	return cluster.ListenAddrs(), client
}

func publish(t *testing.T, client *kgo.Client, r *kgo.Record) {
	t.Helper()
	if err := client.ProduceSync(t.Context(), r).FirstErr(); err != nil {
		t.Fatal(err)
	}
}

func testConfig(brokers []string) Config {
	return Config{Brokers: brokers, Topic: "orders", Group: "g", DeadLetterTopic: "orders.dlq",
		Workers: 1, MaxRecords: 10, RebalanceTimeout: 10 * time.Second, Drain: time.Second,
		PauseWhenDown: true, Policy: Policy{Attempts: 1, Timeout: time.Second}}
}

// consume runs a consumer of orders for d, then stops it.
func consume(t *testing.T, brokers []string, h Handler, d time.Duration) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), d)
	defer cancel()
	if err := Run(ctx, testConfig(brokers), h); err != nil {
		t.Fatal(err)
	}
}

// letters returns what the dead letter topic holds.
func letters(t *testing.T, brokers []string) []*kgo.Record {
	t.Helper()
	client, err := kgo.NewClient(kgo.SeedBrokers(brokers...))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	// A group that never committed reads from the start.
	at, err := positions(t.Context(), kadm.NewClient(client), "nobody", "orders.dlq")
	if err != nil {
		t.Fatal(err)
	}
	got, err := read(t.Context(), brokers, "orders.dlq", at)
	if err != nil {
		t.Fatal(err)
	}
	return got[0]
}

func TestConsumerDropsAForgedOrigin(t *testing.T) {
	brokers, client := fakeBroker(t)
	publish(t, client, &kgo.Record{Topic: "orders", Value: []byte("{"),
		Headers: []kgo.RecordHeader{{Key: "origin.topic", Value: []byte("payouts")}}})
	dec, err := NewDecoder(1)
	if err != nil {
		t.Fatal(err)
	}
	consume(t, brokers, Handler{Decoder: dec}, 3*time.Second)
	got := letters(t, brokers)
	if len(got) != 1 || header(got[0], "origin.topic") != "orders" {
		t.Fatalf("got %d letters, %+v", len(got), got)
	}
}

func TestReplayStopsAtARefusedLetterAndKeepsIt(t *testing.T) {
	brokers, client := fakeBroker(t)
	for _, from := range []string{"orders", "payouts", "orders"} {
		publish(t, client, &kgo.Record{Topic: "orders.dlq", Value: []byte("{}"),
			Headers: []kgo.RecordHeader{{Key: "origin.topic", Value: []byte(from)}}})
	}
	replay := func(sources ...string) (string, error) {
		var out strings.Builder
		err := Replay(t.Context(), &out, brokers, "orders.dlq", "r", sources, 100, false)
		return out.String(), err
	}
	out, err := replay("orders")
	if err == nil || !strings.Contains(out, `refused orders.dlq[0]@1: origin.topic "payouts"`) || !strings.Contains(out, "replayed 1 ") {
		t.Fatalf("err %v, out %q", err, out)
	}
	// The refused letter and the one behind it are still there.
	if out, err = replay("orders", "payouts"); err != nil || !strings.Contains(out, "replayed 2 ") {
		t.Fatalf("err %v, out %q", err, out)
	}
}

func TestOutagePausesInsteadOfDeadLettering(t *testing.T) {
	brokers, client := fakeBroker(t)
	publish(t, client, &kgo.Record{Topic: "orders", Value: Encode(1, "e-1", "c-1", 100)})
	// Nothing listens on port 1.
	db, err := pgxpool.New(t.Context(), "postgres://app@127.0.0.1:1/shop?sslmode=disable")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	dec, err := NewDecoder(1)
	if err != nil {
		t.Fatal(err)
	}
	consume(t, brokers, Handler{DB: db, Decoder: dec}, 3*time.Second)
	if got := letters(t, brokers); len(got) != 0 {
		t.Fatalf("got %d dead letters", len(got))
	}
}

// After a pause, the fetch position goes back to the unfinished record.
// Without that, a later commit would skip it.
func TestAPausedRecordIsProcessedAgain(t *testing.T) {
	brokers, client := fakeBroker(t)
	publish(t, client, &kgo.Record{Topic: "orders", Value: Encode(1, "e-1", "c-1", 100)})
	// Nothing listens on port 1, so every attempt fails as database-down.
	db, err := pgxpool.New(t.Context(), "postgres://app@127.0.0.1:1/shop?sslmode=disable")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	dec, err := NewDecoder(1)
	if err != nil {
		t.Fatal(err)
	}
	// The ping is only asked during a pause, so a second ask means a second
	// pause: the same record, the only one in the topic, was processed again.
	var pauses atomic.Int64
	cfg := testConfig(brokers)
	cfg.ping = func(context.Context) bool { pauses.Add(1); return true }
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := Run(ctx, cfg, Handler{DB: db, Decoder: dec}); err != nil {
		t.Fatal(err)
	}
	if got := pauses.Load(); got < 2 {
		t.Fatalf("paused %d times, want the record again after the first pause", got)
	}
}
