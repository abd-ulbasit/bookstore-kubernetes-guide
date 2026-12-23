package consumer

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// Handler does the work of one event. It is safe to call twice with the same
// event: every delivery guarantee that loses nothing delivers some twice.
type Handler struct {
	DB      *pgxpool.Pool
	Decoder Decoder
	Work    time.Duration // stands in for a slow call to another service
	Member  string        // written to work_log
}

func (h Handler) Handle(ctx context.Context, payload []byte) error {
	e, err := h.Decoder.Decode(payload)
	if err != nil {
		return err
	}
	if _, err := h.DB.Exec(ctx, `INSERT INTO work_log (event_id, member) VALUES ($1, $2)`, e.EventID, h.Member); err != nil {
		return err
	}
	select {
	case <-time.After(h.Work):
	case <-ctx.Done():
		return ctx.Err()
	}
	var down bool
	if err := h.DB.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM provider_down WHERE customer = $1)`, e.Customer).Scan(&down); err != nil {
		return err
	}
	if down {
		return errors.New("payment provider answered 503")
	}
	// One statement, so the dedup key and the effect commit together.
	_, err = h.DB.Exec(ctx, `INSERT INTO applied (event_id, customer, amount_cents) VALUES ($1, $2, $3)
		ON CONFLICT (event_id) DO NOTHING`, e.EventID, e.Customer, e.Amount())
	return err
}
