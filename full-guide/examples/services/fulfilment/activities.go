package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"time"

	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/temporal"
)

// Activities do the work. Each runs at least once: a worker that dies after the
// provider answered and before the server heard of it leaves the server no
// choice but to run it again. So every request carries a key that is the same
// on every attempt.
type Activities struct {
	Provider string // base URL
	HTTP     *http.Client
	// NoChargeKey removes the key from the charge, to show the double charge.
	NoChargeKey bool
}

// alertAfter is the attempt at which a failing refund tells a person. It keeps
// being tried afterwards.
const alertAfter = 5

func (a *Activities) post(ctx context.Context, op string, in Input) error {
	body, err := json.Marshal(request{Order: in.ID, Card: in.Card})
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, a.Provider+"/"+op, bytes.NewReader(body))
	if err != nil {
		return err
	}
	if !(op == opCharge && a.NoChargeKey) {
		req.Header.Set("Idempotency-Key", in.ID+"/"+op)
	}
	res, err := a.HTTP.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	msg, _ := io.ReadAll(io.LimitReader(res.Body, 200))
	switch {
	case res.StatusCode == http.StatusPaymentRequired:
		// The bank said no. Asking again gets the same answer.
		return temporal.NewNonRetryableApplicationError("card declined for "+in.Customer, errDeclined, nil)
	case res.StatusCode >= 300:
		return fmt.Errorf("%s: %s: %s", op, res.Status, bytes.TrimSpace(msg))
	}
	return nil
}

func (a *Activities) ReserveStock(ctx context.Context, in Input) error {
	return a.post(ctx, opReserve, in)
}

func (a *Activities) ReleaseStock(ctx context.Context, in Input) error {
	return a.post(ctx, opRelease, in)
}

func (a *Activities) FraudCheck(ctx context.Context, in Input) error {
	return a.post(ctx, opFraud, in)
}

func (a *Activities) ChargeCard(ctx context.Context, in Input) error {
	return a.post(ctx, opCharge, in)
}

func (a *Activities) RefundCard(ctx context.Context, in Input) error {
	err := a.post(ctx, opRefund, in)
	if err != nil && activity.IsActivity(ctx) && activity.GetInfo(ctx).Attempt == alertAfter {
		activity.GetLogger(ctx).Error("refund keeps failing, telling a person", "order", in.ID, "error", err)
		if aerr := a.post(ctx, opAlert, in); aerr != nil {
			activity.GetLogger(ctx).Error("alert failed", "error", aerr)
		}
	}
	return err
}

// BookShipment takes BookSeconds, and says every second that it is still at it.
func (a *Activities) BookShipment(ctx context.Context, in Input) error {
	for range in.BookSeconds {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Second):
		}
		if !in.NoHeartbeat && activity.IsActivity(ctx) {
			activity.RecordHeartbeat(ctx)
		}
	}
	return a.post(ctx, opShip, in)
}

func (a *Activities) CancelShipment(ctx context.Context, in Input) error {
	return a.post(ctx, opUnship, in)
}

func (a *Activities) Finish(ctx context.Context, in Input) error {
	return a.post(ctx, opFinish, in)
}
