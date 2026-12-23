package readiness

import (
	"context"
	"errors"
	"testing"
	"time"
)

func ok(context.Context) error { return nil }

func TestAllHealthy(t *testing.T) {
	c := &Checker{Timeout: time.Second, Checks: []Check{{Name: "postgres", Probe: ok}, {Name: "cache", Probe: ok, Optional: true}}}
	report, err := c.Ready(context.Background())
	if err != nil || len(report) != 2 || HTTPStatus(err) != 200 {
		t.Fatalf("report %v, err %v", report, err)
	}
}

func TestFailureIsReported(t *testing.T) {
	down := func(context.Context) error { return errors.New("connection refused") }
	c := &Checker{Timeout: time.Second, Checks: []Check{{Name: "cache", Probe: down, Optional: true}}}
	report, err := c.Ready(context.Background())
	if err != nil {
		t.Fatalf("an optional check failed readiness: %v", err)
	}
	if report[0].Detail != "connection refused" {
		t.Fatalf("detail = %q", report[0].Detail)
	}
}

func TestRequiredFailureIsNotReady(t *testing.T) {
	down := func(context.Context) error { return errors.New("connection refused") }
	c := &Checker{Timeout: time.Second, Checks: []Check{{Name: "cache", Probe: ok}, {Name: "postgres", Probe: down}}}
	if _, err := c.Ready(context.Background()); HTTPStatus(err) != 503 {
		t.Fatalf("err = %v", err)
	}
}

func TestNoChecksIsNotReady(t *testing.T) {
	_, err := (&Checker{}).Ready(context.Background())
	if !errors.Is(err, ErrNoChecks) || HTTPStatus(err) != 503 {
		t.Fatalf("err = %v", err)
	}
}
