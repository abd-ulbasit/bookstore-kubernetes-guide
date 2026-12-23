// Command load is the small load generator of the lab.
//
// The default mode is open loop: it starts requests at a fixed rate whether or
// not earlier ones have answered, as independent callers do. A tool that waits
// for each answer slows down with the server and hides the queue.
//
//	load -url URL -rate 200 -for 10s      a steady rate
//	load -url URL -burst 200              that many at once
//	load -url URL -slow 500 -for 8s       senders of one body byte a second
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	target := flag.String("url", "http://127.0.0.1:8080/orders", "")
	body := flag.String("body", `{"book_id":1,"qty":1}`, "POST this; empty for GET")
	rate := flag.Int("rate", 100, "requests started per second")
	dur := flag.Duration("for", 10*time.Second, "")
	timeout := flag.Duration("timeout", time.Second, "how long a caller waits")
	burst := flag.Int("burst", 0, "send this many at once instead")
	slow := flag.Int("slow", 0, "open this many slow senders instead")
	flag.Parse()

	if *slow > 0 {
		slowSenders(*target, *slow, *dur)
		return
	}

	client := &http.Client{Timeout: *timeout, Transport: &http.Transport{
		MaxIdleConns: 1000, MaxIdleConnsPerHost: 1000,
	}}
	var mu sync.Mutex
	codes := map[string]int{}
	var ok, all []time.Duration
	var wg sync.WaitGroup
	one := func() {
		start := time.Now()
		var resp *http.Response
		var err error
		if *body == "" {
			resp, err = client.Get(*target)
		} else {
			resp, err = client.Post(*target, "application/json", strings.NewReader(*body))
		}
		code := "no_answer"
		if err == nil {
			// An answer cut off half way is not an answer.
			if _, err = io.Copy(io.Discard, resp.Body); err == nil {
				code = fmt.Sprint(resp.StatusCode)
			}
			_ = resp.Body.Close()
		}
		took := time.Since(start)
		mu.Lock()
		defer mu.Unlock()
		codes[code]++
		all = append(all, took)
		if code == "200" || code == "201" {
			ok = append(ok, took)
		}
	}

	start := time.Now()
	sent := 0
	if *burst > 0 {
		for range *burst {
			wg.Go(one)
			sent++
		}
	} else {
		// Catch up after a late wake-up, so the offered rate stays true.
		for time.Since(start) < *dur {
			for due := int(time.Since(start).Seconds() * float64(*rate)); sent < due; sent++ {
				wg.Go(one)
			}
			time.Sleep(time.Millisecond)
		}
	}
	offered := time.Since(start)
	wg.Wait()

	keys := make([]string, 0, len(codes))
	for k := range codes {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	line := fmt.Sprintf("sent=%d", sent)
	for _, k := range keys {
		line += fmt.Sprintf(" %s=%d", k, codes[k])
	}
	if *burst == 0 {
		line += fmt.Sprintf(" goodput=%.0f/s", float64(len(ok))/offered.Seconds())
	}
	fmt.Printf("%s p50_ok=%s p99_ok=%s p99_all=%s\n", line,
		percentile(ok, 50), percentile(ok, 99), percentile(all, 99))
}

func percentile(d []time.Duration, p int) string {
	if len(d) == 0 {
		return "-"
	}
	slices.Sort(d)
	return d[(len(d)-1)*p/100].Round(time.Millisecond).String()
}

// slowSenders opens n connections, promises a 100 byte body on each and sends
// it one byte a second. After dur it counts what the server did.
func slowSenders(target string, n int, dur time.Duration) {
	u, err := url.Parse(target)
	if err != nil {
		panic(err)
	}
	var open, answered, closed atomic.Int64
	ctx, cancel := context.WithTimeout(context.Background(), dur)
	defer cancel()
	var wg sync.WaitGroup
	for range n {
		wg.Go(func() {
			conn, err := net.Dial("tcp", u.Host)
			if err != nil {
				return
			}
			defer func() { _ = conn.Close() }()
			_, _ = fmt.Fprintf(conn, "POST %s HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{", u.Path, u.Host)
			done := make(chan string, 1)
			go func() {
				buf := make([]byte, 64)
				k, _ := conn.Read(buf)
				done <- string(buf[:k])
			}()
			tick := time.NewTicker(time.Second)
			defer tick.Stop()
			for {
				select {
				case <-ctx.Done():
					open.Add(1)
					return
				case got := <-done:
					if strings.HasPrefix(got, "HTTP/1.1 408") {
						answered.Add(1)
					} else {
						closed.Add(1)
					}
					return
				case <-tick.C:
					_, _ = conn.Write([]byte(" "))
				}
			}
		})
	}
	wg.Wait()
	fmt.Printf("slow=%d still_open=%d got_408=%d closed_without_408=%d after=%s\n",
		n, open.Load(), answered.Load(), closed.Load(), dur)
}
