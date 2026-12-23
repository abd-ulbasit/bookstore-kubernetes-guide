// Package readiness answers the question behind /readyz: can this replica
// serve? It runs every dependency check, records each result, and returns an
// error when a required dependency fails.
package readiness

import (
	"context"
	"errors"
	"fmt"
	"time"
)

// Check is one dependency. An optional dependency is reported but does not
// take the replica out of service.
type Check struct {
	Name     string
	Optional bool
	Probe    func(context.Context) error
}

// Status is the recorded result of one check.
type Status struct {
	Name     string
	Optional bool
	Detail   string // "ok" or the failure
}

// Checker runs the checks in order, each under its own time limit.
type Checker struct {
	Timeout time.Duration
	Checks  []Check
}

// ErrNoChecks guards against an empty configuration that would always pass.
var ErrNoChecks = errors.New("readiness: no checks configured")

// Ready returns the status of every check. The error is nil only if the
// replica should receive traffic.
func (c *Checker) Ready(ctx context.Context) ([]Status, error) {
	if len(c.Checks) == 0 {
		return nil, ErrNoChecks
	}
	var err error
	report := make([]Status, 0, len(c.Checks))
	for _, check := range c.Checks {
		status := Status{Name: check.Name, Optional: check.Optional, Detail: "ok"}
		if err = c.probe(ctx, check); err != nil {
			status.Detail = err.Error()
			if check.Optional {
				err = nil
			} else {
				err = fmt.Errorf("%s: %w", check.Name, err)
			}
		}
		report = append(report, status)
	}
	return report, err
}

func (c *Checker) probe(ctx context.Context, check Check) error {
	ctx, cancel := context.WithTimeout(ctx, c.Timeout)
	defer cancel()
	return check.Probe(ctx)
}

// HTTPStatus maps the result to what the kubelet reads.
func HTTPStatus(err error) int {
	if err != nil {
		return 503
	}
	return 200
}
