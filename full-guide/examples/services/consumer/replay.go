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
// The topic a letter goes back to comes from a header, so only the topics in
// sources are written to. At any other letter the replay of that partition
// stops: a commit is one number per partition, so committing a later letter
// would move the group past the refused one, and no later run would see it.
//
// Progress is kept as the offsets of a group of its own, committed after each
// publish. A crash in between publishes one message twice, which the handler's
// idempotency absorbs.
func Replay(ctx context.Context, out io.Writer, brokers []string, dlq, group string, sources []string, rate int, dryRun bool) error {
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
	n, refused := 0, 0
	for _, p := range slices.Sorted(maps.Keys(letters)) {
		for _, r := range letters[p] {
			to, ok := target(r, sources)
			if !ok {
				fmt.Fprintf(out, "refused %s[%d]@%d: origin.topic %q is not a source topic\n", dlq, p, r.Offset, to)
				refused++
				break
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
	if refused > 0 {
		return fmt.Errorf("refused %d dead letters", refused)
	}
	return nil
}

// target is the topic a dead letter may be replayed to, and whether it may.
func target(r *kgo.Record, sources []string) (string, bool) {
	to := header(r, "origin.topic")
	return to, to != "" && slices.Contains(sources, to)
}
