//go:build rebuild

// check.sh copies this file next to the program and runs it there.
package main

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/stretchr/testify/mock"
	"go.temporal.io/sdk/testsuite"
)

const day = 24 * time.Hour

// returnRun runs one return in the test environment. The parcel arrives after
// the given time (never, if negative), and the first `failures` refunds fail.
func returnRun(t *testing.T, arrives time.Duration, failures int) (result string, refunds int, took time.Duration) {
	var s testsuite.WorkflowTestSuite
	env := s.NewTestWorkflowEnvironment()
	env.RegisterActivity(&Activities{})
	env.OnActivity("RefundCard", mock.Anything, mock.Anything).Return(func(context.Context, Input) error {
		if failures > 0 {
			failures--
			return errors.New("the payment company is down")
		}
		refunds++
		return nil
	}).Maybe()
	if arrives >= 0 {
		env.RegisterDelayedCallback(func() { env.SignalWorkflow("returned", nil) }, arrives)
	}
	start := env.Now()
	env.ExecuteWorkflow(Return, Input{ID: "order-1"})
	if err := env.GetWorkflowError(); err != nil {
		t.Fatalf("the return failed: %v", err)
	}
	if err := env.GetWorkflowResult(&result); err != nil {
		t.Fatal(err)
	}
	return result, refunds, env.Now().Sub(start)
}

func TestReturnParcelOnDay29IsRefundedOnce(t *testing.T) {
	result, refunds, _ := returnRun(t, 29*day, 0)
	if result != "refunded" || refunds != 1 {
		t.Fatalf("got %q with %d refunds", result, refunds)
	}
}

func TestReturnNoParcelClosesAfter30Days(t *testing.T) {
	result, refunds, took := returnRun(t, -1, 0)
	if result != "closed" || refunds != 0 || took < 30*day || took > 31*day {
		t.Fatalf("got %q with %d refunds after %s", result, refunds, took)
	}
}

func TestReturnParcelOnDay31IsTooLate(t *testing.T) {
	result, refunds, _ := returnRun(t, 31*day, 0)
	if result != "closed" || refunds != 0 {
		t.Fatalf("got %q with %d refunds", result, refunds)
	}
}

func TestReturnRefundThatFails8TimesIsStillMade(t *testing.T) {
	result, refunds, _ := returnRun(t, day, 8)
	if result != "refunded" || refunds != 1 {
		t.Fatalf("got %q with %d refunds", result, refunds)
	}
}
