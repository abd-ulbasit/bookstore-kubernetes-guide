package consumer

import (
	"context"
	"hash/fnv"
	"sync"

	"github.com/twmb/franz-go/pkg/kgo"
)

// batch is the records of one poll and which of them are finished.
type batch struct {
	parts map[int32][]*kgo.Record // offset order, one topic
	mu    sync.Mutex
	done  map[*kgo.Record]bool
}

func newBatch(records []*kgo.Record) *batch {
	b := &batch{parts: map[int32][]*kgo.Record{}, done: map[*kgo.Record]bool{}}
	for _, r := range records {
		b.parts[r.Partition] = append(b.parts[r.Partition], r)
	}
	return b
}

// split divides each partition at its first unfinished record. A commit is one
// number per partition and means "everything before this is done", so a record
// finished after a gap must not be committed. It will be delivered again, and
// the idempotent handler absorbs it.
func (b *batch) split() (commit []*kgo.Record, rewind map[int32]int64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	rewind = map[int32]int64{}
	for p, records := range b.parts {
		n := 0
		for n < len(records) && b.done[records[n]] {
			n++
		}
		if n > 0 {
			commit = append(commit, records[n-1])
		}
		if n < len(records) {
			rewind[p] = records[n].Offset
		}
	}
	return commit, rewind
}

// run processes the batch with a fixed number of workers. All records of one
// key go to the same worker, in offset order, so order per key holds. Order
// between keys does not, and one hot key still has only one worker.
//
// process returns false to abandon the batch: nothing more is started. Once
// quit is closed nothing more is started either, and work in flight goes on
// until ctx ends.
func (b *batch) run(ctx context.Context, quit <-chan struct{}, workers int, process func(context.Context, *kgo.Record) bool) {
	ctx, abandon := context.WithCancel(ctx)
	defer abandon()
	queues := make([][]*kgo.Record, max(1, workers))
	for _, records := range b.parts {
		for _, r := range records {
			h := fnv.New32a()
			_, _ = h.Write(r.Key)
			w := h.Sum32() % uint32(len(queues))
			queues[w] = append(queues[w], r)
		}
	}
	var wg sync.WaitGroup
	for _, q := range queues {
		wg.Go(func() {
			for _, r := range q {
				select {
				case <-quit:
					return
				case <-ctx.Done():
					return
				default:
				}
				if !process(ctx, r) {
					abandon()
					return
				}
				b.mu.Lock()
				b.done[r] = true
				b.mu.Unlock()
			}
		})
	}
	wg.Wait()
}
