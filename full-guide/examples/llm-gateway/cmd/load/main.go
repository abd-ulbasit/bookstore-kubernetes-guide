// Command load is the lab's client. It runs in a Pod beside the gateway, so
// that the times it measures do not include a port-forward.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

var (
	url     = flag.String("url", "http://llm-gateway.p12-26-gateway:8080", "gateway base URL")
	tenant  = flag.String("tenant", "chat", "whose key to send; read from KEY_<TENANT>")
	tokens  = flag.Int("max", 20, "max_tokens; the simulator is told to produce exactly this many")
	words   = flag.Int("words", 4, "words in the prompt")
	count   = flag.Int("n", 1, "requests to send at once")
	runFor  = flag.Duration("for", 20*time.Second, "how long loop runs")
	workers = flag.Int("workers", 4, "parallel loops")
	hold    = flag.Duration("hold", 20*time.Second, "how long stall keeps its connection")
	rate    = flag.Int("rate", 0, "bytes a second that stall reads; 0 stops reading")
	forge   = flag.String("forge", "", "value for an X-Tenant-ID header")
	key     = flag.String("key", "", "send this key instead of the tenant's")
	leave   = flag.Duration("leave", 0, "give up after this long")
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: load idle|one|many|loop|stall|get [flags]")
		os.Exit(2)
	}
	mode := os.Args[1]
	_ = flag.CommandLine.Parse(os.Args[2:])
	switch mode {
	case "idle":
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
		defer stop()
		<-ctx.Done()
	case "one":
		r := send()
		fmt.Printf("status=%d first_piece_ms=%d total_ms=%d pieces=%d end=%s %s\n",
			r.status, r.first.Milliseconds(), r.total.Milliseconds(), r.pieces, r.end, r.extra)
	case "many":
		many()
	case "loop":
		loop()
	case "stall":
		stall()
	case "get":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, flag.Arg(0), nil)
		res, err := client.Do(req)
		if err != nil {
			fmt.Println("error:", err)
			os.Exit(1)
		}
		defer res.Body.Close()
		_, _ = io.Copy(os.Stdout, res.Body)
	default:
		os.Exit(2)
	}
}

// Every request opens its own connection, so that a Service spreads requests
// over the gateway's replicas.
var client = &http.Client{Transport: &http.Transport{DisableKeepAlives: true}}

func body() string {
	prompt := strings.TrimSpace(strings.Repeat("book ", *words))
	b, _ := json.Marshal(map[string]any{
		"model": "bookstore-sim", "stream": true, "max_tokens": *tokens, "ignore_eos": true,
		"messages": []map[string]string{{"role": "user", "content": prompt}},
	})
	return string(b)
}

func apiKey() string {
	if *key != "" {
		return *key
	}
	return os.Getenv("KEY_" + strings.ToUpper(*tenant))
}

type result struct {
	status, pieces int
	first, total   time.Duration
	queued         int
	end, extra     string
}

func send() result {
	ctx := context.Background()
	if *leave > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, *leave)
		defer cancel()
	}
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, *url+"/v1/chat/completions", strings.NewReader(body()))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+apiKey())
	if *forge != "" {
		req.Header.Set("X-Tenant-ID", *forge)
	}
	start := time.Now()
	res, err := client.Do(req)
	if err != nil {
		out := result{end: "transport_error", total: time.Since(start), extra: err.Error()}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			out.end, out.extra = "client_left", ""
		}
		return out
	}
	defer res.Body.Close()
	out := result{status: res.StatusCode, end: "cut"}
	_, _ = fmt.Sscan(res.Header.Get("X-Queue-Wait-Ms"), &out.queued)
	if res.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(res.Body, 300))
		out.end, out.total = "refused", time.Since(start)
		out.extra = fmt.Sprintf("retry_after=%q body=%s", res.Header.Get("Retry-After"), strings.TrimSpace(string(msg)))
		return out
	}
	lines := bufio.NewScanner(res.Body)
	for lines.Scan() {
		data, ok := strings.CutPrefix(lines.Text(), "data: ")
		switch {
		case !ok:
		case data == "[DONE]":
			out.end = "done"
		case strings.Contains(data, `"error"`):
			out.end, out.extra = "error_event", data
		case strings.Contains(data, `"content":`):
			if out.pieces++; out.pieces == 1 {
				out.first = time.Since(start)
			}
		case strings.Contains(data, `"usage":{`):
			var chunk struct {
				Usage struct {
					In  int `json:"prompt_tokens"`
					Out int `json:"completion_tokens"`
				} `json:"usage"`
			}
			if json.Unmarshal([]byte(data), &chunk) == nil {
				out.extra = fmt.Sprintf("usage_in=%d usage_out=%d", chunk.Usage.In, chunk.Usage.Out)
			}
		}
	}
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		out.end = "client_left"
	}
	out.total = time.Since(start)
	return out
}

func many() {
	results := make([]result, *count)
	var wg sync.WaitGroup
	start := time.Now()
	for i := range results {
		wg.Go(func() { results[i] = send() })
	}
	wg.Wait()
	ends := map[string]int{}
	var queued []int
	for _, r := range results {
		k := fmt.Sprintf("%d_%s", r.status, r.end)
		if r.status != http.StatusOK {
			k += " " + r.extra
		}
		ends[k]++
		if r.status == http.StatusOK {
			queued = append(queued, r.queued)
		}
	}
	fmt.Printf("tenant=%s sent=%d wall_ms=%d", *tenant, *count, time.Since(start).Milliseconds())
	if len(queued) > 0 {
		slices.Sort(queued)
		fmt.Printf(" served=%d queue_wait_ms: median=%d max=%d", len(queued), queued[len(queued)/2], queued[len(queued)-1])
	}
	fmt.Println()
	for _, k := range slices.Sorted(func(yield func(string) bool) {
		for k := range ends {
			if !yield(k) {
				return
			}
		}
	}) {
		fmt.Printf("  %d x %s\n", ends[k], k)
	}
}

func loop() {
	var mu sync.Mutex
	ends := map[string]int{}
	total := 0
	until := time.Now().Add(*runFor)
	var wg sync.WaitGroup
	for range *workers {
		wg.Go(func() {
			for time.Now().Before(until) {
				r := send()
				mu.Lock()
				total++
				ends[fmt.Sprintf("%d_%s", r.status, r.end)]++
				mu.Unlock()
				time.Sleep(100 * time.Millisecond)
			}
		})
	}
	wg.Wait()
	b, _ := json.Marshal(ends)
	fmt.Printf("requests=%d outcomes=%s\n", total, b)
}

// stall sends a request and then reads badly. Its receive buffer is small, so
// that the pressure reaches the server after kilobytes and not megabytes.
func stall() {
	host := strings.TrimPrefix(*url, "http://")
	dialer := net.Dialer{Control: func(_, _ string, c syscall.RawConn) error {
		return c.Control(func(fd uintptr) {
			_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_RCVBUF, 4096)
		})
	}}
	conn, err := dialer.Dial("tcp", host)
	if err != nil {
		fmt.Println("error:", err)
		os.Exit(1)
	}
	defer conn.Close()
	b := body()
	fmt.Fprintf(conn, "POST /v1/chat/completions HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		host, apiKey(), len(b), b)
	first := make([]byte, 64)
	n, _ := conn.Read(first)
	start, read := time.Now(), n
	for time.Since(start) < *hold {
		time.Sleep(time.Second)
		if *rate > 0 {
			_ = conn.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
			got, _ := io.ReadFull(conn, make([]byte, *rate))
			read += got
		}
	}
	// Now drain, to learn whether the server had given up on us.
	_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
	rest, _ := io.ReadAll(conn)
	fmt.Printf("held %ds, read %d bytes while holding and %d after, answer complete=%v\n",
		int(hold.Seconds()), read, len(rest), strings.Contains(string(rest), "[DONE]"))
}
