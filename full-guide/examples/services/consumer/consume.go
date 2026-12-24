package consumer

import (
	"context"
	"fmt"
	"io"
	"log"
	"maps"
	"net/http"
	"slices"
	"sync/atomic"
	"time"

	"github.com/twmb/franz-go/pkg/kgo"
)

// Retry configures the delayed retry topic; an empty Topic turns it off.
type Retry struct {
	Topic  string
	Delay  time.Duration
	Rounds int
}

// Config is everything a consumer can be told. Several zero values are the
// broken settings that the lab shows.
type Config struct {
	Brokers          []string
	Topic, Group     string
	DeadLetterTopic  string
	Member           string
	Workers          int
	MaxRecords       int           // bound on the work of one poll
	RebalanceTimeout time.Duration // how long one batch may hold up the group
	Drain            time.Duration // time for in-flight work after a stop
	NextGen          bool          // the KIP-848 group protocol
	PauseWhenDown    bool
	Retry            Retry
	Policy           Policy

	ping func(context.Context) bool // tests replace it; nil asks the database
}

// deadLetters counts by class. Every class exists at zero from the start: an
// alert cannot see the increase of a series that is born at one.
var deadLetters = func() map[string]*atomic.Int64 {
	m := map[string]*atomic.Int64{}
	for _, c := range []string{"malformed", "schema", "constraint", "database", "database-down", "timeout", "temporary"} {
		m[c] = new(atomic.Int64)
	}
	return m
}()

// Metrics serves the counters in the Prometheus text format.
func Metrics(w http.ResponseWriter, _ *http.Request) {
	writeMetrics(w)
}

func writeMetrics(w io.Writer) {
	fmt.Fprintln(w, "# TYPE consumer_dead_letters_total counter")
	for _, c := range slices.Sorted(maps.Keys(deadLetters)) {
		fmt.Fprintf(w, "consumer_dead_letters_total{class=%q} %d\n", c, deadLetters[c].Load())
	}
}

type consumer struct {
	cfg    Config
	client *kgo.Client
	h      Handler
	ping   func(context.Context) bool
}

// Run consumes until ctx ends, then drains, commits and leaves the group.
func Run(ctx context.Context, cfg Config, h Handler) error {
	logAssignment := func(what string) func(context.Context, *kgo.Client, map[string][]int32) {
		return func(_ context.Context, _ *kgo.Client, parts map[string][]int32) {
			if len(parts) > 0 {
				log.Printf("partitions %s: %v", what, parts[cfg.Topic])
			}
		}
	}
	opts := []kgo.Opt{
		kgo.SeedBrokers(cfg.Brokers...),
		kgo.ConsumerGroup(cfg.Group),
		kgo.ConsumeTopics(cfg.Topic),
		kgo.ConsumeStartOffset(kgo.NewOffset().AtStart()),
		// Offsets are committed by this program, after the work.
		kgo.DisableAutoCommit(),
		// The group may not take a partition away while its records are being
		// processed. The price: a batch slower than the rebalance timeout gets
		// this member removed.
		kgo.BlockRebalanceOnPoll(),
		kgo.RebalanceTimeout(cfg.RebalanceTimeout),
		kgo.OnPartitionsAssigned(logAssignment("assigned")),
		kgo.OnPartitionsRevoked(logAssignment("revoked")),
		kgo.OnPartitionsLost(logAssignment("lost")),
		kgo.OnPartitionsCallbackBlocked(func(context.Context, *kgo.Client) {
			log.Print("a rebalance is waiting for this batch to finish")
		}),
	}
	if cfg.NextGen {
		opts = append(opts, kgo.ServerSideBalancer())
	}
	client, err := kgo.NewClient(opts...)
	if err != nil {
		return err
	}
	// Leaving the group hands the partitions over now, not after a timeout.
	defer client.CloseAllowingRebalance()
	c := consumer{cfg: cfg, client: client, h: h, ping: cfg.ping}
	if c.ping == nil {
		c.ping = c.pingDatabase
	}

	// Work outlives ctx by at most Drain.
	work, stopWork := context.WithCancel(context.WithoutCancel(ctx))
	defer stopWork()
	context.AfterFunc(ctx, func() { time.AfterFunc(cfg.Drain, stopWork) })

	for ctx.Err() == nil {
		fetches := client.PollRecords(ctx, cfg.MaxRecords)
		fetches.EachError(func(_ string, p int32, err error) {
			if ctx.Err() == nil {
				log.Printf("fetch partition %d: %v", p, err)
			}
		})
		c.batch(ctx, work, fetches.Records())
		client.AllowRebalance()
	}
	log.Print("stopped polling, work in flight is done or given up: leaving the group")
	return nil
}

func (c consumer) batch(ctx, work context.Context, records []*kgo.Record) {
	if len(records) == 0 {
		return
	}
	start := time.Now()
	b := newBatch(records)
	b.run(work, ctx.Done(), c.cfg.Workers, c.process)
	commit, rewind := b.split()

	cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if err := c.client.CommitRecords(cctx, commit...); err != nil {
		// Typically: the group removed us. Another member does this work again.
		log.Printf("commit of %d records refused: %v", len(records), err)
	} else {
		log.Printf("batch of %d took %v", len(records), time.Since(start).Round(100*time.Millisecond))
	}
	if len(rewind) == 0 || ctx.Err() != nil {
		return
	}
	// The batch was abandoned. Put the fetch position back, so that the next
	// poll returns the unfinished records, and wait without polling. The
	// client goes on sending heartbeats, so the member stays in the group.
	offsets := map[int32]kgo.EpochOffset{}
	for p, o := range rewind {
		offsets[p] = kgo.EpochOffset{Epoch: -1, Offset: o}
	}
	c.client.SetOffsets(map[string]map[int32]kgo.EpochOffset{c.cfg.Topic: offsets})
	c.client.AllowRebalance()
	log.Printf("paused at %v", rewind)
	for wait := time.Second; ctx.Err() == nil; wait = min(2*wait, 10*time.Second) {
		select {
		case <-time.After(wait):
		case <-ctx.Done():
		}
		if c.ping(ctx) {
			log.Print("resumed")
			return
		}
	}
}

func (c consumer) pingDatabase(ctx context.Context) bool {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	return c.h.DB.Ping(ctx) == nil
}

// process takes one record as far as it can go. True means the offset may be
// committed: the work is done, or the message is safely somewhere else.
func (c consumer) process(ctx context.Context, r *kgo.Record) bool {
	distrust(r, c.cfg.Retry.Topic)
	if wait := time.Until(notBefore(r)); wait > 0 {
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			return false
		}
	}
	policy := c.cfg.Policy
	policy.RetryDown = !c.cfg.PauseWhenDown
	attempts, err := policy.Do(ctx, func(ctx context.Context) error { return c.h.Handle(ctx, r.Value) })
	if err == nil {
		return true
	}
	if ctx.Err() != nil {
		return false
	}
	kind, class := Classify(err)
	// A failure while the database cannot be reached says nothing about the message.
	if kind != Bad && c.cfg.PauseWhenDown && (kind == Down || !c.ping(ctx)) {
		return false
	}
	var next *kgo.Record
	if kind == Temporary && c.cfg.Retry.Topic != "" {
		if again, ok := retryLater(r, c.cfg.Retry, attempts, time.Now()); ok {
			next = again
		}
	}
	dead := next == nil
	if dead {
		next = deadLetter(c.cfg.DeadLetterTopic, r, class, attempts)
	}
	// Publish first, commit second: a crash in between repeats, never loses.
	if err := c.client.ProduceSync(ctx, next).FirstErr(); err != nil {
		log.Printf("publish to %s: %v", next.Topic, err)
		return false
	}
	if dead {
		deadLetters[class].Add(1)
	}
	log.Printf("partition %d offset %d: %s after %d attempts, sent to %s", r.Partition, r.Offset, class, attempts, next.Topic)
	return true
}
