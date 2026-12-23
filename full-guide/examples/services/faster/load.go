package faster

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// LoadConfig describes one load run. With Rate zero the load is closed-loop:
// Workers clients, each waiting for an answer before the next request. With a
// Rate it is open-loop: requests are due on a fixed schedule whatever the
// server does.
type LoadConfig struct {
	Method   string
	URL      string // "{n}" is replaced by the request's sequence number
	Workers  int
	Rate     int // requests per second
	Duration time.Duration

	sleep func(time.Duration) // tests replace it; nil means time.Sleep
}

// LoadResult holds one latency per successful request, sorted.
type LoadResult struct {
	Latencies []time.Duration
	Errors    int
	Elapsed   time.Duration
}

// maxInFlight bounds the open-loop client, so that a dead server cannot make
// it use up its own memory. A request refused by the bound counts as an error.
const maxInFlight = 5000

// Load runs cfg until its duration has passed and every request has ended.
func Load(ctx context.Context, cfg LoadConfig) LoadResult {
	client := &http.Client{
		Timeout:   10 * time.Second,
		Transport: &http.Transport{MaxIdleConnsPerHost: maxInFlight},
	}
	defer client.CloseIdleConnections()

	var (
		mu  sync.Mutex
		res LoadResult
		wg  sync.WaitGroup
	)
	// one sends request n and records the time since due.
	one := func(n int, due time.Time) {
		err := send(ctx, client, cfg.Method, strings.ReplaceAll(cfg.URL, "{n}", strconv.Itoa(n)))
		took := time.Since(due)
		mu.Lock()
		defer mu.Unlock()
		if err != nil {
			res.Errors++
			return
		}
		res.Latencies = append(res.Latencies, took)
	}

	start := time.Now()
	if cfg.Rate <= 0 {
		for w := range cfg.Workers {
			wg.Go(func() {
				for n := w; time.Since(start) < cfg.Duration && ctx.Err() == nil; n += cfg.Workers {
					one(n, time.Now())
				}
			})
		}
	} else {
		sleep := cfg.sleep
		if sleep == nil {
			sleep = time.Sleep
		}
		interval := time.Second / time.Duration(cfg.Rate)
		slots := make(chan struct{}, maxInFlight)
		for n := 0; time.Duration(n)*interval < cfg.Duration && ctx.Err() == nil; n++ {
			// The latency clock starts when the request was due, not when it
			// was sent. A client that falls behind must not hide the delay.
			due := start.Add(time.Duration(n) * interval)
			sleep(time.Until(due))
			select {
			case slots <- struct{}{}:
				wg.Go(func() {
					defer func() { <-slots }()
					one(n, due)
				})
			default:
				mu.Lock()
				res.Errors++
				mu.Unlock()
			}
		}
	}
	wg.Wait()
	res.Elapsed = time.Since(start)
	slices.Sort(res.Latencies)
	return res
}

func send(ctx context.Context, c *http.Client, method, url string) error {
	req, err := http.NewRequestWithContext(ctx, method, url, nil)
	if err != nil {
		return err
	}
	resp, err := c.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	// Read to the end, or the connection cannot be reused.
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		return err
	}
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("status %d", resp.StatusCode)
	}
	return nil
}

// Quantile returns the latency that q of the requests did not exceed.
func (r LoadResult) Quantile(q float64) time.Duration {
	if len(r.Latencies) == 0 {
		return 0
	}
	i := int(q*float64(len(r.Latencies))+0.999999) - 1
	return r.Latencies[min(max(i, 0), len(r.Latencies)-1)]
}

func (r LoadResult) String() string {
	var sum time.Duration
	for _, l := range r.Latencies {
		sum += l
	}
	var mean time.Duration
	if len(r.Latencies) > 0 {
		mean = sum / time.Duration(len(r.Latencies))
	}
	ms := func(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }
	return fmt.Sprintf("ok=%d errors=%d rps=%.0f ms: mean=%.1f p50=%.1f p99=%.1f p99.9=%.1f max=%.1f",
		len(r.Latencies), r.Errors, float64(len(r.Latencies))/r.Elapsed.Seconds(),
		ms(mean), ms(r.Quantile(0.5)), ms(r.Quantile(0.99)), ms(r.Quantile(0.999)), ms(r.Quantile(1)))
}
