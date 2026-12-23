package consumer

import (
	"context"
	"fmt"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/twmb/franz-go/pkg/kgo"
)

func records(keys ...string) (rs []*kgo.Record) {
	next := map[int32]int64{}
	for _, k := range keys {
		p := int32(0)
		if k[0] == 'z' {
			p = 1
		}
		rs = append(rs, &kgo.Record{Key: []byte(k), Partition: p, Offset: next[p]})
		next[p]++
	}
	return rs
}

func TestOrderPerKeyAndWorkInParallel(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var keys []string
		// 5 keys and 8 workers: the counts share no factor, so handing records
		// to workers in turn would split a key over several of them.
		for i := range 64 {
			keys = append(keys, fmt.Sprintf("k%d", i%5))
		}
		var mu sync.Mutex
		seen := map[string][]int64{}
		start := time.Now()
		b := newBatch(records(keys...))
		b.run(t.Context(), nil, 8, func(_ context.Context, r *kgo.Record) bool {
			// Later records finish sooner, so a split key runs out of order.
			time.Sleep(time.Duration(64-r.Offset) * time.Second)
			mu.Lock()
			defer mu.Unlock()
			seen[string(r.Key)] = append(seen[string(r.Key)], r.Offset)
			return true
		})
		for k, offsets := range seen {
			if !slices.IsSorted(offsets) {
				t.Errorf("key %s ran out of order: %v", k, offsets)
			}
		}
		// One after another takes the sum of 1 to 64 seconds.
		if took := time.Since(start); took >= 2080*time.Second {
			t.Errorf("no parallel work: %v", took)
		}
		commit, rewind := b.split()
		if len(commit) != 1 || commit[0].Offset != 63 || len(rewind) != 0 {
			t.Errorf("commit %v rewind %v", commit, rewind)
		}
	})
}

// A finished record behind an unfinished one must not move the offset.
func TestCommitStopsAtTheFirstGap(t *testing.T) {
	rs := records("a", "b", "c", "z1")
	b := newBatch(rs)
	b.done[rs[0]], b.done[rs[2]], b.done[rs[3]] = true, true, true
	commit, rewind := b.split()
	slices.SortFunc(commit, func(x, y *kgo.Record) int { return int(x.Partition - y.Partition) })
	if len(commit) != 2 || commit[0] != rs[0] || commit[1] != rs[3] || len(rewind) != 1 || rewind[0] != 1 {
		t.Fatalf("commit %v, rewind %v", commit, rewind)
	}
}

func TestAbandonLeavesTheRestUnfinished(t *testing.T) {
	b := newBatch(records("a", "a", "a"))
	b.run(t.Context(), nil, 4, func(_ context.Context, r *kgo.Record) bool { return r.Offset == 0 })
	commit, rewind := b.split()
	if len(commit) != 1 || commit[0].Offset != 0 || rewind[0] != 1 {
		t.Fatalf("commit %v, rewind %v", commit, rewind)
	}
}

// A stop lets the record in flight finish and starts no other.
func TestQuitFinishesInFlightOnly(t *testing.T) {
	quit := make(chan struct{})
	b := newBatch(records("a", "a", "a"))
	b.run(t.Context(), quit, 1, func(context.Context, *kgo.Record) bool { close(quit); return true })
	if commit, rewind := b.split(); commit[0].Offset != 0 || rewind[0] != 1 {
		t.Fatalf("commit %v, rewind %v", commit, rewind)
	}
}
