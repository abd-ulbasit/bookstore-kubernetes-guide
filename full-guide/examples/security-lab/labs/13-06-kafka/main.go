// Command kclient is the small Kafka client that lab 13-06-kafka runs in Pods.
// It is a lab tool, not part of the Bookstore. Every subcommand reads the
// same environment:
//
//	KAFKA_BOOTSTRAP  host:port of the TLS listener
//	KAFKA_CA         PEM file with the cluster CA certificate
//	KAFKA_CERT       PEM file with the KafkaUser certificate
//	KAFKA_KEY        PEM file with the KafkaUser private key
//	DATABASE_URL     the lab Postgres, which holds the producer's list of
//	                 acknowledged records and the consumers' ledgers
//
// Subcommands: produce, verify, isr, consume.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kgo"
)

func die(format string, a ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", a...)
	os.Exit(1)
}

func stamp() string { return time.Now().UTC().Format("15:04:05.000") }

func base() []kgo.Opt {
	ca, err := os.ReadFile(os.Getenv("KAFKA_CA"))
	if err != nil {
		die("read CA: %v", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		die("KAFKA_CA holds no certificate")
	}
	pair, err := tls.LoadX509KeyPair(os.Getenv("KAFKA_CERT"), os.Getenv("KAFKA_KEY"))
	if err != nil {
		die("load client certificate: %v", err)
	}
	return []kgo.Opt{
		kgo.SeedBrokers(os.Getenv("KAFKA_BOOTSTRAP")),
		kgo.DialTLSConfig(&tls.Config{RootCAs: pool, Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS13}),
	}
}

func must[T any](v T, err error) T {
	if err != nil {
		die("%v", err)
	}
	return v
}

func db(ctx context.Context) *pgx.Conn {
	return must(pgx.Connect(ctx, os.Getenv("DATABASE_URL")))
}

func main() {
	if len(os.Args) < 2 {
		die("usage: kclient produce|verify|isr|consume [flags]")
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	args := os.Args[2:]
	switch os.Args[1] {
	case "produce":
		produce(ctx, args)
	case "verify":
		verify(ctx, args)
	case "isr":
		isr(ctx, args)
	case "consume":
		consume(ctx, args)
	default:
		die("unknown subcommand %q", os.Args[1])
	}
}

// produce sends N numbered records at a fixed rate and records, in Postgres,
// the ones the broker acknowledged.
func produce(ctx context.Context, args []string) {
	fs := flag.NewFlagSet("produce", flag.ExitOnError)
	topic := fs.String("topic", "", "topic")
	run := fs.String("run", "", "run label, the prefix of every record value")
	n := fs.Int("n", 1000, "records to send")
	rate := fs.Int("rate", 500, "records per second")
	acks := fs.String("acks", "all", "1 or all")
	size := fs.Int("size", 200, "record value size in bytes")
	timeout := fs.Duration("timeout", 60*time.Second, "delivery timeout of one record")
	retries := fs.Int("retries", -1, "record retries; -1 keeps the client default (unlimited until the timeout)")
	fs.Parse(args)

	opts := append(base(), kgo.RecordDeliveryTimeout(*timeout))
	switch *acks {
	case "1":
		// Idempotent writes need acks=all, so acks=1 turns them off.
		opts = append(opts, kgo.RequiredAcks(kgo.LeaderAck()), kgo.DisableIdempotentWrite())
	case "all":
		opts = append(opts, kgo.RequiredAcks(kgo.AllISRAcks()))
	default:
		die("acks must be 1 or all")
	}
	if *retries >= 0 {
		opts = append(opts, kgo.RecordRetries(*retries))
	}
	cl := must(kgo.NewClient(opts...))
	defer cl.Close()
	conn := db(ctx)
	defer conn.Close(ctx)

	type ack struct {
		id   int
		part int32
		off  int64
	}
	var (
		mu     sync.Mutex
		acked  []ack
		failed int
		errs   = map[string]int{}
	)
	pad := strings.Repeat("x", max(0, *size-len(*run)-12))
	fmt.Printf("%s producing run=%s topic=%s acks=%s n=%d rate=%d/s\n", stamp(), *run, *topic, *acks, *n, *rate)
	start := time.Now()
	tick := time.NewTicker(10 * time.Millisecond)
	defer tick.Stop()
	per := max(1, *rate/100)
	for i := 1; i <= *n; {
		select {
		case <-ctx.Done():
			die("interrupted")
		case <-tick.C:
		}
		for j := 0; j < per && i <= *n; j, i = j+1, i+1 {
			id := i
			val := fmt.Sprintf("%s:%06d:%s", *run, id, pad)
			cl.Produce(ctx, &kgo.Record{Topic: *topic, Key: []byte(strconv.Itoa(id)), Value: []byte(val)}, func(r *kgo.Record, err error) {
				mu.Lock()
				defer mu.Unlock()
				if err != nil {
					failed++
					msg := err.Error()
					if len(msg) > 110 {
						msg = msg[:110]
					}
					errs[msg]++
					return
				}
				acked = append(acked, ack{id, r.Partition, r.Offset})
			})
		}
	}
	fmt.Printf("%s all %d records handed to the client in %.1fs, waiting for the answers\n", stamp(), *n, time.Since(start).Seconds())
	if err := cl.Flush(ctx); err != nil {
		fmt.Fprintf(os.Stderr, "flush: %v\n", err)
	}
	rows := make([][]any, 0, len(acked))
	for _, a := range acked {
		rows = append(rows, []any{*run, a.id, a.part, a.off})
	}
	must(conn.CopyFrom(ctx, pgx.Identifier{"acked"}, []string{"run", "id", "part", "off"}, pgx.CopyFromRows(rows)))
	fmt.Printf("%s run=%s acks=%s sent=%d acked=%d failed=%d elapsed=%.1fs\n", stamp(), *run, *acks, *n, len(acked), failed, time.Since(start).Seconds())
	keys := make([]string, 0, len(errs))
	for k := range errs {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		fmt.Printf("  failed %d x %s\n", errs[k], k)
	}
}

// verify reads a topic from the start to its end offsets and sets the records
// in the log against the acknowledged list in Postgres.
func verify(ctx context.Context, args []string) {
	fs := flag.NewFlagSet("verify", flag.ExitOnError)
	topic := fs.String("topic", "", "topic")
	run := fs.String("run", "", "run label")
	fs.Parse(args)

	cl := must(kgo.NewClient(append(base(), kgo.ConsumeTopics(*topic), kgo.ConsumeResetOffset(kgo.NewOffset().AtStart()))...))
	defer cl.Close()
	adm := kadm.NewClient(cl)
	// Brokers that have just come back can refuse a connection for a moment.
	var ends kadm.ListedOffsets
	for try := 0; ; try++ {
		var err error
		if ends, err = adm.ListEndOffsets(ctx, *topic); err == nil {
			err = ends.Error()
		}
		if err == nil {
			break
		}
		if try >= 20 {
			die("end offsets: %v", err)
		}
		time.Sleep(3 * time.Second)
	}
	want := map[int32]int64{}
	ends.Each(func(o kadm.ListedOffset) { want[o.Partition] = o.Offset })
	got := map[int32]int64{}
	done := func() bool {
		for p, e := range want {
			if got[p] < e {
				return false
			}
		}
		return true
	}
	seen := map[int]int{}
	lastPerPart := map[int32]int{}
	inversions, globalInversions, lastGlobal := 0, 0, 0
	records := 0
	var firstIDs []int
	cctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	for !done() {
		fetches := cl.PollFetches(cctx)
		if cctx.Err() != nil {
			die("timed out reading %s: got %v of %v", *topic, got, want)
		}
		fetches.EachRecord(func(r *kgo.Record) {
			got[r.Partition] = r.Offset + 1
			parts := strings.SplitN(string(r.Value), ":", 3)
			if len(parts) < 3 || parts[0] != *run {
				return
			}
			id, err := strconv.Atoi(parts[1])
			if err != nil {
				return
			}
			records++
			seen[id]++
			if id < lastPerPart[r.Partition] {
				inversions++
			}
			lastPerPart[r.Partition] = id
			if id < lastGlobal {
				globalInversions++
			}
			lastGlobal = id
			if len(firstIDs) < 3 {
				firstIDs = append(firstIDs, id)
			}
		})
	}
	conn := db(ctx)
	defer conn.Close(ctx)
	rows := must(conn.Query(ctx, "SELECT id FROM acked WHERE run = $1 ORDER BY id", *run))
	acked := map[int]bool{}
	for rows.Next() {
		var id int
		must(0, rows.Scan(&id))
		acked[id] = true
	}
	rows.Close()
	var lost []int
	for id := range acked {
		if seen[id] == 0 {
			lost = append(lost, id)
		}
	}
	sort.Ints(lost)
	dups := 0
	for _, c := range seen {
		if c > 1 {
			dups += c - 1
		}
	}
	fmt.Printf("run=%s topic=%s log_records=%d distinct_ids=%d acked=%d lost_acked=%d duplicates_in_log=%d\n",
		*run, *topic, records, len(seen), len(acked), len(lost), dups)
	if len(lost) > 0 {
		fmt.Printf("lost ids: first=%d last=%d (%d of the %d acknowledged records are not in the log)\n", lost[0], lost[len(lost)-1], len(lost), len(acked))
	}
	fmt.Printf("out_of_order inside_one_partition=%d across_the_topic=%d\n", inversions, globalInversions)
}

// isr prints leader, replicas and in-sync replicas of each partition. With
// -isr N it waits until every partition has a leader and exactly N in-sync
// replicas, and exits 1 when that does not happen in time.
func isr(ctx context.Context, args []string) {
	fs := flag.NewFlagSet("isr", flag.ExitOnError)
	topic := fs.String("topic", "", "topic")
	want := fs.Int("isr", 0, "wait until every partition has exactly this many in-sync replicas")
	wait := fs.Duration("wait", 180*time.Second, "how long to wait")
	fs.Parse(args)
	cl := must(kgo.NewClient(append(base(), kgo.RequestRetries(2), kgo.RetryTimeout(10*time.Second))...))
	defer cl.Close()
	adm := kadm.NewClient(cl)
	deadline := time.Now().Add(*wait)
	for {
		mctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		td, err := adm.ListTopics(mctx, *topic)
		cancel()
		ok := err == nil
		var lines []string
		if err != nil {
			lines = append(lines, fmt.Sprintf("%s metadata: %v", *topic, err))
		} else {
			for _, p := range td[*topic].Partitions.Sorted() {
				lines = append(lines, fmt.Sprintf("%s partition %d leader=%d replicas=%v isr=%v", *topic, p.Partition, p.Leader, p.Replicas, p.ISR))
				if len(p.ISR) != *want || p.Leader < 0 {
					ok = false
				}
			}
		}
		if *want == 0 {
			ok = err == nil
		}
		if ok || *want == 0 || time.Now().After(deadline) {
			fmt.Println(strings.Join(lines, "\n"))
			if !ok {
				os.Exit(1)
			}
			return
		}
		time.Sleep(3 * time.Second)
	}
}

// consume is a group member that "charges" every record it reads: one row in
// the deliveries table and one in a ledger, then it commits the batch. With
// -dedupe the ledger has a primary key and the insert is ON CONFLICT DO
// NOTHING, in the same transaction as the delivery row.
func consume(ctx context.Context, args []string) {
	fs := flag.NewFlagSet("consume", flag.ExitOnError)
	topic := fs.String("topic", "", "topic")
	group := fs.String("group", "", "consumer group")
	name := fs.String("name", "", "consumer name for the ledger")
	dedupe := fs.Bool("dedupe", false, "use the ledger with a primary key")
	delay := fs.Duration("delay", 5*time.Millisecond, "time one record takes to process")
	fs.Parse(args)

	logf := func(format string, a ...any) { fmt.Printf("%s %s %s\n", stamp(), *name, fmt.Sprintf(format, a...)) }
	cl := must(kgo.NewClient(append(base(),
		kgo.ConsumerGroup(*group), kgo.ConsumeTopics(*topic),
		kgo.ConsumeResetOffset(kgo.NewOffset().AtStart()),
		kgo.DisableAutoCommit(),
		kgo.SessionTimeout(6*time.Second), kgo.HeartbeatInterval(2*time.Second),
		kgo.FetchMaxPartitionBytes(16<<10),
		kgo.OnPartitionsAssigned(func(_ context.Context, _ *kgo.Client, m map[string][]int32) { logf("assigned %v", m) }),
		kgo.OnPartitionsRevoked(func(_ context.Context, _ *kgo.Client, m map[string][]int32) { logf("revoked %v", m) }),
		kgo.OnPartitionsLost(func(_ context.Context, _ *kgo.Client, m map[string][]int32) { logf("lost %v", m) }),
	)...))
	defer cl.Close()
	conn := db(ctx)
	defer conn.Close(ctx)
	ledger := "ledger_plain"
	insert := "INSERT INTO ledger_plain (id, consumer) VALUES ($1, $2)"
	if *dedupe {
		ledger = "ledger_dedup"
		insert = "INSERT INTO ledger_dedup (id, consumer) VALUES ($1, $2) ON CONFLICT (id) DO NOTHING"
	}
	logf("started group=%s topic=%s ledger=%s", *group, *topic, ledger)
	for {
		fetches := cl.PollFetches(ctx)
		if fetches.IsClientClosed() || ctx.Err() != nil {
			return
		}
		for _, e := range fetches.Errors() {
			logf("fetch error %s/%d: %v", e.Topic, e.Partition, e.Err)
		}
		var done []*kgo.Record
		fetches.EachRecord(func(r *kgo.Record) {
			parts := strings.SplitN(string(r.Value), ":", 3)
			id := parts[0] + ":" + parts[1]
			tx, err := conn.Begin(ctx)
			if err != nil {
				die("begin: %v", err)
			}
			_, e1 := tx.Exec(ctx, "INSERT INTO deliveries (grp, id, consumer) VALUES ($1, $2, $3)", *group, id, *name)
			_, e2 := tx.Exec(ctx, insert, id, *name)
			if err := errors.Join(e1, e2); err != nil {
				tx.Rollback(ctx)
				die("process %s: %v", id, err)
			}
			if err := tx.Commit(ctx); err != nil {
				die("commit: %v", err)
			}
			time.Sleep(*delay)
			done = append(done, r)
		})
		if len(done) > 0 {
			if err := cl.CommitRecords(ctx, done...); err != nil {
				logf("commit offsets: %v", err)
			}
		}
	}
}
