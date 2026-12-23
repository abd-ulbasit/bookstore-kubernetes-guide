package plans

import (
	"context"
	"math"
	"slices"
	"sync"
	"time"
)

// Timing is the spread of repeated measurements.
type Timing struct{ Min, Median, Max time.Duration }

// Spread reports the smallest, middle and largest of d.
func Spread(d []time.Duration) Timing {
	return Timing{Quantile(d, 0), Quantile(d, 0.5), Quantile(d, 1)}
}

// Quantile is the nearest-rank quantile q (0 to 1) of d, or 0 for no data.
func Quantile(d []time.Duration, q float64) time.Duration {
	if len(d) == 0 {
		return 0
	}
	sorted := slices.Sorted(slices.Values(d))
	rank := int(math.Ceil(q * float64(len(sorted))))
	return sorted[max(rank, 1)-1]
}

// Load sends a primary-key lookup every Every, each with its own Deadline,
// while Reports goroutines run a slow statement one after another.
type Load struct {
	Duration, Every, Deadline time.Duration
	Reports                   int
	ReportSeconds             float64
	BookID                    string
}

// Result counts the lookups. The pool numbers belong to the lookups' pool.
type Result struct {
	OK, Failed       int
	P50, P99         time.Duration
	Waited, GaveUp   int64 // acquires that waited, and acquires cancelled
	MostAcquiredSeen int32
}

// The slow statement only waits, so the server's CPU stays idle while the
// connection that carries it is busy. It stands in for a report held up by a
// lock, a slow disk or a remote server.
const reportSQL = `SELECT pg_sleep($1)`

// Run drives both kinds of request for Duration. lookups and reports may be the
// same Repo, which is the fault, or two, which is one fix.
func (l Load) Run(ctx context.Context, lookups, reports *Repo) Result {
	ctx, cancel := context.WithTimeout(ctx, l.Duration)
	defer cancel()
	waited := lookups.pool.Stat().EmptyAcquireCount()
	gaveUp := lookups.pool.Stat().CanceledAcquireCount()

	var wg sync.WaitGroup
	for range l.Reports {
		wg.Go(func() {
			for ctx.Err() == nil {
				// The error is the end of the run cancelling the wait.
				_, _ = reports.pool.Exec(ctx, reportSQL, l.ReportSeconds)
			}
		})
	}

	var (
		mu   sync.Mutex
		res  Result
		took []time.Duration
	)
	var busiest int32 // written by this goroutine only
	tick := time.NewTicker(l.Every)
	defer tick.Stop()
	for ctx.Err() == nil {
		select {
		case <-ctx.Done():
		case <-tick.C:
			// Sampled between lookups, so it shows what the next one will find.
			busiest = max(busiest, lookups.pool.Stat().AcquiredConns())
			wg.Go(func() {
				// Not derived from ctx: a lookup sent just before the end of the
				// run keeps its own deadline and is not counted as a failure.
				one, stop := context.WithTimeout(context.Background(), l.Deadline)
				defer stop()
				start := time.Now()
				_, err := lookups.Get(one, l.BookID)
				d := time.Since(start)

				mu.Lock()
				defer mu.Unlock()
				took = append(took, d)
				if err != nil {
					res.Failed++
				} else {
					res.OK++
				}
			})
		}
	}
	wg.Wait()
	res.MostAcquiredSeen = busiest

	res.P50, res.P99 = Quantile(took, 0.5), Quantile(took, 0.99)
	res.Waited = lookups.pool.Stat().EmptyAcquireCount() - waited
	res.GaveUp = lookups.pool.Stat().CanceledAcquireCount() - gaveUp
	return res
}
