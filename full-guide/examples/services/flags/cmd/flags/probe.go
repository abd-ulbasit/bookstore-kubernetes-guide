package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	books "github.com/bookstore-platform/flags"
)

var client = &http.Client{Timeout: 5 * time.Second,
	Transport: &http.Transport{MaxIdleConnsPerHost: 16}}

type answer struct {
	books.Response
	status int
}

func search(base, user, tenant, id, query string) (answer, error) {
	req, err := http.NewRequest(http.MethodGet, base+"/search?q="+query, nil)
	if err != nil {
		return answer{}, err
	}
	req.Header.Set("X-User-ID", user)
	req.Header.Set("X-Tenant-ID", tenant)
	req.Header.Set("X-Request-ID", id)
	res, err := client.Do(req)
	if err != nil {
		return answer{}, err
	}
	defer res.Body.Close()
	a := answer{status: res.StatusCode}
	return a, json.NewDecoder(res.Body).Decode(&a.Response)
}

// outcome is the one word a request is counted under.
func outcome(a answer, err error) string {
	switch {
	case err != nil:
		return "unreachable"
	case a.status == http.StatusServiceUnavailable:
		return "off"
	case a.status != http.StatusOK:
		return a.FoundBy + "-error"
	case a.FoundBy != a.RankedBy:
		return "mixed"
	}
	return a.FoundBy
}

// probe runs one measurement. Each prints plain lines the lab script reads.
func probe(command string, args []string) error {
	f := flag.NewFlagSet(command, flag.ExitOnError)
	url := f.String("url", "http://books:8080", "service, or flagd's OFREP port for ofrep")
	users := f.Int("users", 10000, "count: how many user ids")
	user := f.String("user", "user-00001", "the user id")
	tenant := f.String("tenant", "", "the tenant")
	list := f.Bool("list", false, "count: print the ids on the new engine, not the totals")
	n := f.Int("n", 12, "same: how many requests")
	duration := f.Duration("for", 30*time.Second, "load: how long")
	quiet := f.Duration("quiet", 5*time.Second, "clean: how long without an error")
	want := f.String("want", "new", "until: the outcome to wait for")
	name := f.String("flag", "search-new-engine", "ofrep: the flag")
	limit := f.Duration("timeout", 3*time.Minute, "until, clean: give up after")
	if err := f.Parse(args); err != nil {
		return err
	}

	switch command {
	case "count":
		count(*url, *tenant, *users, *list)
	case "same":
		seen := make([]string, *n)
		for i := range seen {
			seen[i] = outcome(search(*url, *user, *tenant, fmt.Sprintf("req-%d-%d", time.Now().UnixNano(), i), "go"))
		}
		fmt.Printf("%s, %d requests: %s\n", *user, *n, strings.Join(seen, " "))
	case "load":
		load(*url, *duration)
	case "until":
		for end := time.Now().Add(*limit); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
			if outcome(search(*url, *user, *tenant, "until", "go")) == *want {
				fmt.Println(time.Now().UnixMilli())
				return nil
			}
		}
		return errors.New("timed out waiting for " + *want)
	case "clean":
		return clean(*url, *quiet, *limit)
	case "metrics":
		res, err := client.Get(*url + "/metrics")
		if err != nil {
			return err
		}
		defer res.Body.Close()
		body, err := io.ReadAll(res.Body)
		for line := range strings.Lines(string(body)) {
			if strings.HasPrefix(line, "feature_flag_") || strings.HasPrefix(line, "books_") {
				fmt.Print(line)
			}
		}
		return err
	case "ofrep":
		res, err := client.Post(*url+"/ofrep/v1/evaluate/flags/"+*name, "application/json",
			bytes.NewBufferString(`{"context":{"targetingKey":"`+*user+`"}}`))
		if err != nil {
			return err
		}
		defer res.Body.Close()
		body, err := io.ReadAll(res.Body)
		fmt.Println(strings.TrimSpace(string(body)))
		return err
	case "idle":
		// Not "select {}": with nothing else to wake it, the Go runtime ends
		// such a program as deadlocked, and the container with it.
		stop := make(chan os.Signal, 1)
		signal.Notify(stop, syscall.SIGTERM, os.Interrupt)
		<-stop
	default:
		return errors.New("unknown probe command " + command)
	}
	return nil
}

// count asks once per user id and totals the outcomes.
func count(url, tenant string, users int, list bool) {
	results := make([]string, users)
	var wg sync.WaitGroup
	next := make(chan int)
	for range 8 {
		wg.Go(func() {
			for i := range next {
				results[i] = outcome(search(url, fmt.Sprintf("user-%05d", i), tenant, fmt.Sprintf("count-%d", i), "go"))
			}
		})
	}
	for i := range users {
		next <- i
	}
	close(next)
	wg.Wait()
	totals := map[string]int{}
	for i, r := range results {
		totals[r]++
		if list && r == "new" {
			fmt.Printf("user-%05d\n", i)
		}
	}
	if !list {
		fmt.Printf("users=%d %s\n", users, format(totals))
	}
}

// load sends about 100 requests a second from many users. One query in five
// has a number in it.
func load(url string, duration time.Duration) {
	queries := []string{"go", "kubernetes", "web", "python+3", "release"}
	var mu sync.Mutex
	var wg sync.WaitGroup
	totals, sent := map[string]int{}, 0
	tick := time.NewTicker(10 * time.Millisecond)
	defer tick.Stop()
	for end := time.Now().Add(duration); time.Now().Before(end); <-tick.C {
		sent++
		i := sent
		wg.Go(func() {
			o := outcome(search(url, fmt.Sprintf("user-%05d", i%1000), "", fmt.Sprint(i), queries[i%len(queries)]))
			mu.Lock()
			totals[o]++
			mu.Unlock()
		})
	}
	wg.Wait()
	fmt.Printf("requests=%d %s\n", sent, format(totals))
}

// clean sends the query the new engine cannot answer until no request has
// failed for the quiet period. It prints when the last failure was, when the
// new engine last answered with an error, and how each failure ended.
func clean(url string, quiet, limit time.Duration) error {
	// A new connection for every request, so that the Service spreads them
	// over all the Pods.
	client.Transport = &http.Transport{DisableKeepAlives: true}
	last, failed := time.Now(), map[string]int{}
	var engineError time.Time
	for end := time.Now().Add(limit); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		if o := outcome(search(url, "user-00001", "", "clean", "python+3")); o != "old" {
			last = time.Now()
			failed[o]++
			if o == "new-error" {
				engineError = last
			}
		} else if time.Since(last) >= quiet {
			if engineError.IsZero() {
				return errors.New("the new engine never failed: " + format(failed))
			}
			fmt.Printf("last_failure_ms=%d new_error_ms=%d %s\n", last.UnixMilli(), engineError.UnixMilli(), format(failed))
			return nil
		}
	}
	return errors.New("requests were still failing at the timeout")
}

func format(totals map[string]int) string {
	var parts []string
	for _, k := range []string{"old", "new", "mixed", "off", "old-error", "new-error", "unreachable"} {
		if v, ok := totals[k]; ok {
			parts = append(parts, fmt.Sprintf("%s=%d", k, v))
		}
	}
	return strings.Join(parts, " ")
}
