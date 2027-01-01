package main

import (
	"context"
	"errors"
	"slices"
	"testing"
	"time"

	"github.com/stretchr/testify/mock"
	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/temporal"
	"go.temporal.io/sdk/testsuite"
)

// world runs one order in the SDK's test environment, whose clock jumps over
// timers, and returns the activities that ran, in order.
type world struct {
	env *testsuite.TestWorkflowEnvironment
	ran []string
}

func newWorld(t *testing.T, fail map[string]error) *world {
	var s testsuite.WorkflowTestSuite
	w := &world{env: s.NewTestWorkflowEnvironment()}
	t.Cleanup(func() { w.env.AssertExpectations(t) })
	w.env.RegisterActivity(&Activities{})
	for _, name := range []string{"ReserveStock", "ReleaseStock", "FraudCheck", "ChargeCard", "RefundCard", "BookShipment", "CancelShipment", "Finish"} {
		w.env.OnActivity(name, anything, anything).Return(func(ctx context.Context, _ Input) error {
			w.ran = append(w.ran, activity.GetInfo(ctx).ActivityType.Name)
			return fail[name]
		}).Maybe()
	}
	return w
}

func (w *world) run(release string) error {
	w.env.ExecuteWorkflow(Flow{release}.Order, Input{ID: "order-1"})
	return w.env.GetWorkflowError()
}

func (w *world) shipAfter(d time.Duration) {
	w.env.RegisterDelayedCallback(func() { w.env.SignalWorkflow(signalShipped, nil) }, d)
}

func check(t *testing.T, got []string, want ...string) {
	t.Helper()
	if !slices.Equal(got, want) {
		t.Fatalf("activities ran:\n got %v\nwant %v", got, want)
	}
}

func appError(t *testing.T, err error, kind string) {
	t.Helper()
	var app *temporal.ApplicationError
	if !errors.As(err, &app) || app.Type() != kind {
		t.Fatalf("got error %v, want an application error of type %q", err, kind)
	}
}

// Three days of waiting, in a few milliseconds.
func TestShippedAfterThreeDays(t *testing.T) {
	w := newWorld(t, nil)
	w.shipAfter(72*time.Hour - time.Minute)
	if err := w.run(V1); err != nil {
		t.Fatal(err)
	}
	check(t, w.ran, "ReserveStock", "ChargeCard", "BookShipment", "Finish")
}

func TestNeverShippedIsUndoneNewestFirst(t *testing.T) {
	w := newWorld(t, nil)
	appError(t, w.run(V1), errNeverSent)
	check(t, w.ran, "ReserveStock", "ChargeCard", "BookShipment", "CancelShipment", "RefundCard", "ReleaseStock")
}

func TestDeclinedCardReleasesStockAndIsNotRetried(t *testing.T) {
	declined := temporal.NewNonRetryableApplicationError("card declined", errDeclined, nil)
	w := newWorld(t, map[string]error{"ChargeCard": declined})
	appError(t, w.run(V1), errDeclined)
	// RefundCard is a no-op at the provider when nothing was charged.
	check(t, w.ran, "ReserveStock", "ChargeCard", "RefundCard", "ReleaseStock")
}

func TestCancelWhileWaitingUndoes(t *testing.T) {
	w := newWorld(t, nil)
	w.env.RegisterDelayedCallback(w.env.CancelWorkflow, time.Hour)
	if err := w.run(V1); !temporal.IsCanceledError(err) {
		t.Fatalf("got %v, want cancelled", err)
	}
	check(t, w.ran, "ReserveStock", "ChargeCard", "BookShipment", "CancelShipment", "RefundCard", "ReleaseStock")
}

// The bug the chapter shows: with the cancelled context, no undo step starts.
func TestCancelWithoutDisconnectedContextUndoesNothing(t *testing.T) {
	w := newWorld(t, nil)
	w.env.RegisterDelayedCallback(w.env.CancelWorkflow, time.Hour)
	if err := w.run(NoDisconnect); err == nil {
		t.Fatal("want an error")
	}
	check(t, w.ran, "ReserveStock", "ChargeCard", "BookShipment")
}

func TestNewRunsTakeThePatchedStep(t *testing.T) {
	w := newWorld(t, nil)
	w.shipAfter(time.Minute)
	if err := w.run(V2Patched); err != nil {
		t.Fatal(err)
	}
	check(t, w.ran, "ReserveStock", "FraudCheck", "ChargeCard", "BookShipment", "Finish")
}

const anything = mock.Anything
