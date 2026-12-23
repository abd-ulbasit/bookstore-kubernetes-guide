package billing

import (
	"context"
	"errors"
	"testing"
	"time"
)

// scripted fails with each error in turn before the request reaches the
// provider, then charges.
type scripted struct {
	errs    []error
	calls   int
	charged []Request
}

func (s *scripted) Charge(_ context.Context, r Request) (string, error) {
	s.calls++
	if len(s.errs) > 0 {
		err := s.errs[0]
		s.errs = s.errs[1:]
		return "", err
	}
	s.charged = append(s.charged, r)
	return "rcpt-1", nil
}

func noWait(context.Context, time.Duration) error { return nil }

func TestRetriesAfterAConnectionError(t *testing.T) {
	g := &scripted{errs: []error{errors.New("dial: refused")}}
	c := &Charger{Gateway: g, Attempts: 3, Wait: noWait}
	receipt, err := c.Charge(context.Background(), "inv-1", 1200)
	if err != nil || receipt != "rcpt-1" || g.calls != 2 || len(g.charged) != 1 {
		t.Fatalf("receipt %q, err %v, calls %d", receipt, err, g.calls)
	}
}

func TestDeclinedIsNotRetried(t *testing.T) {
	g := &scripted{errs: []error{ErrDeclined, nil}}
	c := &Charger{Gateway: g, Attempts: 3, Wait: noWait}
	if _, err := c.Charge(context.Background(), "inv-1", 1200); !errors.Is(err, ErrDeclined) || g.calls != 1 {
		t.Fatalf("err %v, calls %d", err, g.calls)
	}
}

func TestGivesUp(t *testing.T) {
	down := errors.New("dial: refused")
	g := &scripted{errs: []error{down, down}}
	c := &Charger{Gateway: g, Attempts: 2, Wait: noWait}
	if _, err := c.Charge(context.Background(), "inv-1", 1200); !errors.Is(err, down) {
		t.Fatalf("err %v", err)
	}
}
