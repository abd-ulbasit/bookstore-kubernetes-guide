package quota

import (
	"testing"
	"time"
)

func at(month time.Month, day int) time.Time {
	return time.Date(2027, month, day, 12, 0, 0, 0, time.UTC)
}

func TestLimitAndReset(t *testing.T) {
	m, err := NewMeter(Account{Tenant: "acme", Plan: "free", SignedUp: at(time.January, 1)})
	if err != nil {
		t.Fatal(err)
	}
	for _, step := range []struct {
		now   time.Time
		units int
		want  bool
	}{
		{at(time.January, 2), 900, true},
		{at(time.January, 3), 101, false},
		{at(time.January, 3), 100, true},
		{at(time.February, 2), 1000, true},
	} {
		got, err := m.Allow("acme", step.units, step.now)
		if err != nil || got != step.want {
			t.Fatalf("Allow(%d at %s) = %v, %v", step.units, step.now, got, err)
		}
	}
}

func TestWindowFollowsTheSignUpDay(t *testing.T) {
	start, end := Window(at(time.January, 15), at(time.March, 14))
	if !start.Equal(at(time.February, 15)) || !end.Equal(at(time.March, 15)) {
		t.Fatalf("window %s to %s", start, end)
	}
}
