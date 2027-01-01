package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"go.temporal.io/api/serviceerror"
	"go.temporal.io/sdk/client"
)

// drive plays the shop and the warehouse: it places orders, and later reports
// each one shipped. Both calls are tried again until they are answered, as a
// real caller would.
type drive struct {
	mode, prefix     string
	n                int
	every, shipAfter time.Duration
	shipOnly         bool
	order            Input
}

var errUnknownOrder = errors.New("unknown order")

type shop interface {
	place(context.Context, Input) error
	shipped(context.Context, string) error
}

func (d drive) run(ctx context.Context, c config) error {
	var s shop
	switch d.mode {
	case "naive":
		s = naiveShop{c.naiveURL}
	case "temporal":
		cl, err := dial(c)
		if err != nil {
			return err
		}
		defer cl.Close()
		s = temporalShop{cl, c.queue}
	default:
		return fmt.Errorf("unknown mode %q", d.mode)
	}

	var wg sync.WaitGroup
	var placed, shipped, lost, failed atomic.Int32
	for i := 1; i <= d.n; i++ {
		in := d.order
		in.ID = fmt.Sprintf("%s-%03d", d.prefix, i)
		wg.Go(func() {
			if !d.shipOnly {
				in.Placed = time.Now()
				if err := retry(ctx, func(ctx context.Context) error { return s.place(ctx, in) }); err != nil {
					fmt.Println("place", in.ID, err)
					failed.Add(1)
					return
				}
				placed.Add(1)
			}
			if d.shipAfter < 0 {
				return
			}
			select {
			case <-time.After(d.shipAfter):
			case <-ctx.Done():
				return
			}
			switch err := retry(ctx, func(ctx context.Context) error { return s.shipped(ctx, in.ID) }); {
			case errors.Is(err, errUnknownOrder):
				lost.Add(1)
			case err != nil:
				fmt.Println("shipped", in.ID, err)
				failed.Add(1)
			default:
				shipped.Add(1)
			}
		})
		select {
		case <-time.After(d.every):
		case <-ctx.Done():
		}
	}
	wg.Wait()
	fmt.Printf("placed=%d shipped_accepted=%d shipped_unknown=%d errors=%d\n",
		placed.Load(), shipped.Load(), lost.Load(), failed.Load())
	return nil
}

// retry tries a call for up to three minutes. A "not found" answer is final.
func retry(ctx context.Context, call func(context.Context) error) error {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	for {
		attempt, done := context.WithTimeout(ctx, 5*time.Second)
		err := call(attempt)
		done()
		if err == nil || errors.Is(err, errUnknownOrder) {
			return err
		}
		select {
		case <-ctx.Done():
			return err
		case <-time.After(time.Second):
		}
	}
}

type naiveShop struct{ url string }

func (s naiveShop) post(ctx context.Context, path string, body []byte) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.url+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	_, _ = io.Copy(io.Discard, res.Body)
	switch {
	case res.StatusCode == http.StatusNotFound:
		return errUnknownOrder
	case res.StatusCode >= 300:
		return errors.New(res.Status)
	}
	return nil
}

func (s naiveShop) place(ctx context.Context, in Input) error {
	body, err := json.Marshal(in)
	if err != nil {
		return err
	}
	return s.post(ctx, "/orders", body)
}

func (s naiveShop) shipped(ctx context.Context, id string) error {
	return s.post(ctx, "/shipped/"+id, nil)
}

type temporalShop struct {
	c     client.Client
	queue string
}

// place uses the order ID as the workflow ID, so a second request for one order
// finds the run that exists and starts no second one.
func (s temporalShop) place(ctx context.Context, in Input) error {
	_, err := s.c.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: in.ID, TaskQueue: s.queue}, workflowType, in)
	return err
}

// shipped is a signal. The server keeps it even if no worker is running, or the
// workflow has not yet reached the line that waits for it.
func (s temporalShop) shipped(ctx context.Context, id string) error {
	err := s.c.SignalWorkflow(ctx, id, "", signalShipped, nil)
	var notFound *serviceerror.NotFound
	if errors.As(err, &notFound) {
		return errUnknownOrder
	}
	return err
}
