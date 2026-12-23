// Command load sends HTTP requests and prints the latency distribution.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/bookstore-platform/faster"
)

func main() {
	var cfg faster.LoadConfig
	flag.StringVar(&cfg.URL, "url", "", `target; "{n}" becomes the request number`)
	flag.StringVar(&cfg.Method, "method", "GET", "HTTP method")
	flag.IntVar(&cfg.Workers, "c", 8, "closed-loop clients, used when -rate is 0")
	flag.IntVar(&cfg.Rate, "rate", 0, "open-loop requests per second")
	flag.DurationVar(&cfg.Duration, "d", 10*time.Second, "how long to send")
	flag.Parse()
	res := faster.Load(context.Background(), cfg)
	kind := fmt.Sprintf("closed c=%d", cfg.Workers)
	if cfg.Rate > 0 {
		kind = fmt.Sprintf("open rate=%d", cfg.Rate)
	}
	fmt.Printf("%-14s %s\n", kind, res)
	if len(res.Latencies) == 0 {
		os.Exit(1)
	}
}
