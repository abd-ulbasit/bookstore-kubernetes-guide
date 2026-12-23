package consumer

import (
	"context"
	"fmt"
	"io"
	"maps"
	"slices"
	"time"

	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kgo"
)

// Replay publishes dead letters back to the topic they came from, at most rate
// a second. It takes the letters that are there when it starts, so a message
// that fails again is not replayed in a loop. With dryRun it only lists them.
//
// Progress is kept as the offsets of a group of its own, committed after each
// publish. A crash in between publishes one message twice, which the handler's
// idempotency absorbs.
func Replay(ctx context.Context, out io.Writer, brokers []string, dlq, group string, rate int, dryRun bool) error {
	client, err := kgo.NewClient(kgo.SeedBrokers(brokers...))
	if err != nil {
		return err
	}
	defer client.Close()
	adm := kadm.NewClient(client)
	at, err := positions(ctx, adm, group, dlq)
	if err != nil {
		return err
	}
	letters, err := read(ctx, brokers, dlq, at)
	if err != nil {
		return err
	}
	tick := time.NewTicker(time.Second / time.Duration(max(1, rate)))
	defer tick.Stop()
	n := 0
	for _, p := range slices.Sorted(maps.Keys(letters)) {
		for _, r := range letters[p] {
			to := header(r, "origin.topic")
			if to == "" {
				return fmt.Errorf("dead letter %d/%d does not say where it came from", p, r.Offset)
			}
			fmt.Fprintf(out, "key=%s class=%s from %s[%s]@%s\n", r.Key, header(r, "error.class"), to, header(r, "origin.partition"), header(r, "origin.offset"))
			n++
			if dryRun {
				continue
			}
			select {
			case <-tick.C:
			case <-ctx.Done():
				return ctx.Err()
			}
			if err := client.ProduceSync(ctx, &kgo.Record{Topic: to, Key: r.Key, Value: r.Value}).FirstErr(); err != nil {
				return err
			}
			o := kadm.Offsets{}
			o.AddOffset(dlq, p, r.Offset+1, -1)
			if err := adm.CommitAllOffsets(ctx, group, o); err != nil {
				return err
			}
		}
	}
	if dryRun {
		fmt.Fprintf(out, "dry run: %d dead letters would be replayed; add -dry-run=false to do it\n", n)
	} else {
		fmt.Fprintf(out, "replayed %d dead letters\n", n)
	}
	return nil
}
