package main

import (
	"errors"
	"time"

	"go.temporal.io/sdk/temporal"
	"go.temporal.io/sdk/workflow"
)

// Input is one order. It is also the workflow's argument, so it is written into
// the history and read again on every replay. Add fields, never change the
// meaning of one: an old run still holds the old value.
type Input struct {
	ID       string
	Customer string
	// Card chooses how the fake provider behaves for this order.
	Card string
	// BookSeconds is how long booking the parcel takes.
	BookSeconds int
	// NoHeartbeat turns the booking heartbeat off, to show what it buys.
	NoHeartbeat bool
	// ShipWithin is how long to wait for "shipped" before giving the money back.
	ShipWithin time.Duration
	Placed     time.Time
}

// The releases of the workflow code. One binary holds all of them so that the
// lab can "deploy a change" by changing a flag. A real service has one.
const (
	V1           = "v1"
	V2Unpatched  = "v2-unpatched"  // a new step, deployed as it is
	V2Patched    = "v2-patched"    // the same step behind GetVersion
	NoDisconnect = "no-disconnect" // v1, but the undo uses the cancelled context
)

const (
	signalShipped  = "shipped"
	defaultShip    = 72 * time.Hour
	taskQueue      = "fulfilment"
	workflowType   = "Order"
	errDeclined    = "CardDeclined"
	errNeverSent   = "NotShipped"
	patchFraudName = "fraud-check"
)

// Flow holds what differs between releases. It must not change while a worker
// runs, or two replays of one run could disagree.
type Flow struct{ Release string }

// Order reserves stock, charges the card, books the parcel, waits until the
// warehouse says it left, and finishes. If a step fails for good, or somebody
// cancels the order, it undoes what it did, newest first.
//
// This function decides and never does: every call to the outside world is an
// activity. The service replays it from the history after a restart, and it
// must make the same decisions in the same order each time.
func (f Flow) Order(ctx workflow.Context, in Input) (string, error) {
	ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
		// One attempt may take this long. A worker that dies is noticed only
		// when it runs out, unless the activity heartbeats.
		StartToCloseTimeout: 10 * time.Second,
		// No MaximumAttempts: an outage is waited out. An error that will
		// never succeed says so itself and is not retried.
		RetryPolicy: &temporal.RetryPolicy{
			InitialInterval:    time.Second,
			BackoffCoefficient: 2,
			MaximumInterval:    10 * time.Second,
		},
	})
	var a *Activities
	var undo []any
	call := func(ctx workflow.Context, activity any) error {
		return workflow.ExecuteActivity(ctx, activity, in).Get(ctx, nil)
	}

	// An undo step is registered before the step it undoes: a call that failed
	// may still have happened. The provider ignores an undo of nothing.
	run := func() error {
		undo = append(undo, a.ReleaseStock)
		if err := call(ctx, a.ReserveStock); err != nil {
			return err
		}
		switch f.Release {
		case V2Unpatched:
			if err := call(ctx, a.FraudCheck); err != nil {
				return err
			}
		case V2Patched:
			// A run that passed this line before the change replays as
			// DefaultVersion and skips the step.
			if workflow.GetVersion(ctx, patchFraudName, workflow.DefaultVersion, 1) == 1 {
				if err := call(ctx, a.FraudCheck); err != nil {
					return err
				}
			}
		}
		undo = append(undo, a.RefundCard)
		if err := call(ctx, a.ChargeCard); err != nil {
			return err
		}
		undo = append(undo, a.CancelShipment)
		if err := call(bookingContext(ctx, in), a.BookShipment); err != nil {
			return err
		}
		if err := waitShipped(ctx, in.ShipWithin); err != nil {
			return err
		}
		return call(ctx, a.Finish)
	}

	cause := run()
	if cause == nil {
		return "finished", nil
	}

	// A cancelled context starts nothing new. The undo steps need one that the
	// cancellation does not reach.
	undoCtx := ctx
	if f.Release != NoDisconnect {
		undoCtx, _ = workflow.NewDisconnectedContext(ctx)
	}
	for i := len(undo) - 1; i >= 0; i-- {
		if err := call(undoCtx, undo[i]); err != nil {
			return "", errors.Join(cause, err)
		}
	}
	return "", cause
}

// bookingContext gives the one long step its own limits. The heartbeat lets the
// service see within seconds that the worker is gone, and it is also the only
// way a cancellation reaches a running activity.
func bookingContext(ctx workflow.Context, in Input) workflow.Context {
	o := workflow.GetActivityOptions(ctx)
	o.StartToCloseTimeout = 2 * time.Minute
	if !in.NoHeartbeat {
		o.HeartbeatTimeout = 5 * time.Second
	}
	// Do not start undoing while the booking may still be running.
	o.WaitForCancellation = true
	return workflow.WithActivityOptions(ctx, o)
}

// waitShipped blocks until the signal, the deadline or a cancellation. It costs
// no process and no memory: the timer is a row in the server's database.
func waitShipped(ctx workflow.Context, within time.Duration) error {
	if within <= 0 {
		within = defaultShip
	}
	timerCtx, stop := workflow.WithCancel(ctx)
	defer stop()
	var err error
	sel := workflow.NewSelector(ctx)
	sel.AddReceive(workflow.GetSignalChannel(ctx, signalShipped), func(c workflow.ReceiveChannel, _ bool) {
		c.Receive(ctx, nil)
	})
	sel.AddFuture(workflow.NewTimer(timerCtx, within), func(f workflow.Future) {
		// A cancelled order ends the timer with the cancellation error.
		if err = f.Get(ctx, nil); err == nil {
			err = temporal.NewApplicationError("the parcel never left", errNeverSent)
		}
	})
	sel.Select(ctx)
	return err
}
