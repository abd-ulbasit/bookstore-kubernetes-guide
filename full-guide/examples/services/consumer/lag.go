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

// PartitionLag is how far behind a group is on one partition.
type PartitionLag struct {
	Partition      int32
	Committed, End int64
	Messages       int64
	Delay          time.Duration // age of the oldest message not yet committed
}

// Lag is measured from outside the consumers: a consumer that is stuck or gone
// cannot report that it is.
//
// This reader assumes every offset holds a record. On a topic written with
// transactions, or a compacted one, it times out; use a lag exporter that
// handles both.
func Lag(ctx context.Context, brokers []string, group, topic string) ([]PartitionLag, error) {
	client, err := kgo.NewClient(kgo.SeedBrokers(brokers...))
	if err != nil {
		return nil, err
	}
	defer client.Close()
	at, err := positions(ctx, kadm.NewClient(client), group, topic)
	if err != nil {
		return nil, err
	}
	// Only the first waiting record of each partition is needed: its timestamp.
	first := map[int32]position{}
	for p, x := range at {
		first[p] = position{next: x.next, end: min(x.end, x.next+1)}
	}
	oldest, err := read(ctx, brokers, topic, first)
	if err != nil {
		return nil, err
	}
	var out []PartitionLag
	for _, p := range slices.Sorted(maps.Keys(at)) {
		l := PartitionLag{Partition: p, Committed: at[p].next, End: at[p].end, Messages: at[p].end - at[p].next}
		if rs := oldest[p]; len(rs) > 0 {
			l.Delay = time.Since(rs[0].Timestamp)
		}
		out = append(out, l)
	}
	return out, nil
}

// PrintLag writes the table that "consumer lag" shows.
func PrintLag(w io.Writer, lags []PartitionLag) {
	var total int64
	fmt.Fprintf(w, "%-9s %10s %10s %12s %14s\n", "partition", "committed", "end", "lag_messages", "delay_seconds")
	for _, l := range lags {
		fmt.Fprintf(w, "%-9d %10d %10d %12d %14.1f\n", l.Partition, l.Committed, l.End, l.Messages, l.Delay.Seconds())
		total += l.Messages
	}
	fmt.Fprintf(w, "total lag_messages: %d\n", total)
}

// LagMetrics writes the same numbers for Prometheus.
func LagMetrics(w io.Writer, lags []PartitionLag) {
	for _, l := range lags {
		fmt.Fprintf(w, "consumer_lag_messages{partition=\"%d\"} %d\n", l.Partition, l.Messages)
		fmt.Fprintf(w, "consumer_delay_seconds{partition=\"%d\"} %.1f\n", l.Partition, l.Delay.Seconds())
	}
}
