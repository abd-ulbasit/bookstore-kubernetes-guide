package stockwatch

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func open(t *testing.T, o Options) *Store {
	t.Helper()
	s, err := Open(o)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

func apply(t *testing.T, s *Store, books ...string) {
	t.Helper()
	for _, b := range books {
		n := int32(1)
		if err := s.Apply(b, &n); err != nil {
			t.Fatal(err)
		}
	}
}

func subscribe(t *testing.T, s *Store, resume string) (*Subscriber, []Message) {
	t.Helper()
	sub, backlog, err := s.Subscribe(nil, resume, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Unsubscribe(sub) })
	return sub, backlog
}

func TestLatestKeepsOneChangePerBookInSeqOrder(t *testing.T) {
	s := open(t, Options{Policy: Latest})
	sub, _ := subscribe(t, s, "")
	apply(t, s, "a", "b", "a") // Seq 1, 2, 3

	batch, err := s.Take(sub)
	if err != nil {
		t.Fatal(err)
	}
	// Replacing "a" in place would give 3, 2: a client cut off after the
	// first would resume after 3 and never see "b".
	if len(batch) != 2 || batch[0].Seq != 2 || batch[1].Seq != 3 || batch[1].Revision != 2 {
		t.Fatalf("batch = %+v", batch)
	}
}

func TestEndDropsTheQueueOfASlowSubscriber(t *testing.T) {
	s := open(t, Options{Policy: End, Queue: 2})
	slow, _ := subscribe(t, s, "")
	fast, _ := subscribe(t, s, "")
	for range 5 {
		apply(t, s, "a") // never blocks, although slow reads nothing
		if got, err := s.Take(fast); err != nil || len(got) != 1 {
			t.Fatalf("fast reader got %v, %v", got, err)
		}
	}
	if _, err := s.Take(slow); !errors.Is(err, errLagged) {
		t.Fatalf("slow reader got %v", err)
	}
	if _, _, queued := s.Stats(); queued != 0 {
		t.Fatalf("queued = %d", queued)
	}
}

func TestSnapshotTokenIsOnlyOnTheLastMessage(t *testing.T) {
	s := open(t, Options{})
	apply(t, s, "b", "a")
	_, backlog := subscribe(t, s, "")
	if len(backlog) != 2 || backlog[0].Token != "" || backlog[1].Token != s.Token(2) {
		t.Fatalf("backlog = %+v", backlog)
	}
}

func TestResumeAfterRestartSendsExactlyWhatWasMissed(t *testing.T) {
	log := filepath.Join(t.TempDir(), "changes")
	first := open(t, Options{LogFile: log})
	apply(t, first, "a", "b", "a")
	seen := first.Token(1)
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	// A crash can leave half a line. No subscriber saw that change.
	f, err := os.OpenFile(log, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.WriteString(`{"seq":4,"bo`); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}

	second := open(t, Options{LogFile: log})
	apply(t, second, "b")
	_, backlog := subscribe(t, second, seen)
	var got []uint64
	for _, m := range backlog {
		got = append(got, m.Change.Seq)
	}
	if len(got) != 3 || got[0] != 2 || got[1] != 3 || got[2] != 4 {
		t.Fatalf("resumed with %v, want 2 3 4", got)
	}
}

func TestTokensThatCannotBeHonoured(t *testing.T) {
	s := open(t, Options{History: 2})
	apply(t, s, "a", "a", "a", "a", "a") // history is trimmed to the last ones
	other := open(t, Options{})
	for name, tok := range map[string]string{
		"older than the history": s.Token(0),
		"ahead of the log":       s.Token(6),
		// s still holds position 4, so only the epoch can refuse this one.
		"from another log": other.Token(4),
	} {
		if _, _, err := s.Subscribe(nil, tok, nil); !errors.Is(err, errTokenExpired) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, _, err := s.Subscribe(nil, "nonsense", nil); !errors.Is(err, errBadToken) {
		t.Errorf("nonsense: %v", err)
	}
}
