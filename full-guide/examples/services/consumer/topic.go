package consumer

import (
	"context"
	"fmt"
	"time"

	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kgo"
)

// position is one partition as a group sees it from outside.
type position struct {
	next, end int64 // next offset the group will process, and the end of the log
}

// positions reads the committed offsets of a group and the end of each
// partition. Neither needs the group to have a live member.
func positions(ctx context.Context, adm *kadm.Client, group, topic string) (map[int32]position, error) {
	starts, err := adm.ListStartOffsets(ctx, topic)
	if err != nil {
		return nil, err
	}
	ends, err := adm.ListEndOffsets(ctx, topic)
	if err != nil {
		return nil, err
	}
	committed, err := adm.FetchOffsets(ctx, group)
	if err != nil {
		return nil, err
	}
	out := map[int32]position{}
	var bad error
	ends.Each(func(end kadm.ListedOffset) {
		start, ok := starts.Lookup(topic, end.Partition)
		if end.Err != nil || !ok || start.Err != nil {
			bad = fmt.Errorf("offsets of partition %d are not available", end.Partition)
			return
		}
		next := start.Offset
		if c, ok := committed.Lookup(topic, end.Partition); ok && c.At > next {
			next = c.At
		}
		out[end.Partition] = position{next: next, end: end.Offset}
	})
	return out, bad
}

// read returns the records between next and end of every partition.
func read(ctx context.Context, brokers []string, topic string, at map[int32]position) (map[int32][]*kgo.Record, error) {
	from, left := map[int32]kgo.Offset{}, 0
	for p, x := range at {
		if x.next < x.end {
			from[p] = kgo.NewOffset().At(x.next)
			left++
		}
	}
	out := map[int32][]*kgo.Record{}
	if left == 0 {
		return out, nil
	}
	client, err := kgo.NewClient(kgo.SeedBrokers(brokers...), kgo.ConsumePartitions(map[string]map[int32]kgo.Offset{topic: from}))
	if err != nil {
		return nil, err
	}
	defer client.Close()
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	for left > 0 {
		fetches := client.PollFetches(ctx)
		if err := fetches.Err(); err != nil {
			return nil, err
		}
		fetches.EachRecord(func(r *kgo.Record) {
			x := at[r.Partition]
			if r.Offset >= x.end {
				return
			}
			out[r.Partition] = append(out[r.Partition], r)
			if r.Offset == x.end-1 {
				left--
			}
		})
	}
	return out, nil
}
