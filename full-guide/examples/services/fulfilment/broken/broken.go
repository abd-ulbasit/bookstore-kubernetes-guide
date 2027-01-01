// Package broken holds workflow code that is wrong on purpose. It is in a
// package of its own so that the static check can be run on it and on the
// real code separately.
package broken

import (
	"math/rand"
	randv2 "math/rand/v2"
	"time"

	"go.temporal.io/sdk/workflow"
)

func start(ctx workflow.Context) workflow.Context {
	return workflow.WithActivityOptions(ctx, workflow.ActivityOptions{StartToCloseTimeout: 10 * time.Second})
}

// Order is the part of the service's order that this code reads.
type Order struct {
	ID, Customer, Card string
	Placed             time.Time
}

func call(ctx workflow.Context, name string, in Order) error {
	return workflow.ExecuteActivity(ctx, name, in).Get(ctx, nil)
}

// Clock checks a fresh order for fraud. "Fresh" is read from the machine's
// clock, so a replay later decides differently from the first run.
func Clock(ctx workflow.Context, in Order) error {
	ctx = start(ctx)
	if err := call(ctx, "ReserveStock", in); err != nil {
		return err
	}
	if time.Since(in.Placed) < 15*time.Second {
		if err := call(ctx, "FraudCheck", in); err != nil {
			return err
		}
	}
	if err := call(ctx, "ChargeCard", in); err != nil {
		return err
	}
	workflow.GetSignalChannel(ctx, "shipped").Receive(ctx, nil)
	return call(ctx, "Finish", in)
}

// Random checks one order in ten. A replay draws a new number.
func Random(ctx workflow.Context, in Order) error {
	if rand.Intn(10) == 0 {
		return call(start(ctx), "FraudCheck", in)
	}
	return nil
}

// RandomV2 is the same mistake with the newer package. workflowcheck v0.7.0
// does not report it, so a clean run of the check proves less than it seems.
func RandomV2(ctx workflow.Context, in Order) error {
	if randv2.IntN(10) == 0 {
		return call(start(ctx), "FraudCheck", in)
	}
	return nil
}

// MapOrder runs one step per entry. Go visits a map in a different order each
// time, so the commands come out in a different order on replay.
func MapOrder(ctx workflow.Context, in Order) error {
	steps := map[string]bool{"ReserveStock": true, "ChargeCard": true, "Finish": true}
	for name := range steps {
		if err := call(start(ctx), name, in); err != nil {
			return err
		}
	}
	return nil
}
