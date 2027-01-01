package main

import (
	"errors"

	"go.temporal.io/sdk/workflow"
)

// Return is the chapter's "Rebuild it": a customer has 30 days to send a
// parcel back.
//
//   - The warehouse reports the parcel with the signal "returned". Refund the
//     card, once, and answer "refunded".
//   - No parcel in 30 days: answer "closed" and refund nothing.
//   - A refund that fails is tried until it works.
//
// RefundCard is the activity to call. rebuild/check.sh checks a copy of this
// file.
func Return(ctx workflow.Context, in Input) (string, error) {
	return "", errors.New("not written yet")
}
