package consumer

import (
	"bytes"
	"fmt"
	"os"
	"testing"
)

func golden(t *testing.T, release int) []byte {
	t.Helper()
	b, err := os.ReadFile(fmt.Sprintf("testdata/producer-r%d.json", release))
	if err != nil {
		t.Fatal(err)
	}
	return bytes.TrimSpace(b)
}

// The files in testdata are what each release has put on the topic. They are
// never edited: old messages stay in the topic and in the dead letters.
func TestProducerStillWritesItsGoldenMessage(t *testing.T) {
	for r := 1; r <= 3; r++ {
		if got := Encode(r, "ev-1", "cust-1", 1250); !bytes.Equal(got, golden(t, r)) {
			t.Errorf("release %d writes %s, golden %s", r, got, golden(t, r))
		}
	}
}

// During a rollout, and after a rollback, a consumer meets the messages of the
// release before and after its own.
func TestAdjacentReleasesAreCompatible(t *testing.T) {
	for c := 1; c <= 3; c++ {
		d, err := NewDecoder(c)
		if err != nil {
			t.Fatal(err)
		}
		for p := max(1, c-1); p <= min(3, c+1); p++ {
			e, err := d.Decode(golden(t, p))
			if err != nil || e.Amount() != 1250 {
				t.Errorf("consumer %d, producer %d: amount %d, err %v", c, p, e.Amount(), err)
			}
		}
	}
}

// Renaming in one release is exactly what must not happen.
func TestRenameWithoutExpandIsRefused(t *testing.T) {
	d, _ := NewDecoder(1)
	if _, err := d.Decode(golden(t, 3)); err == nil {
		t.Fatal("release 1 accepted a message with no amount_cents")
	}
}

func TestDecodeRefusals(t *testing.T) {
	d, _ := NewDecoder(2)
	for name, tc := range map[string]struct{ payload, class string }{
		"not JSON":        {`{`, "malformed"},
		"unknown version": {`{"schema_version":2,"event_id":"a","customer":"b","total_cents":1}`, "schema"},
		"zero amount":     {`{"schema_version":1,"event_id":"a","customer":"b","total_cents":0}`, "schema"},
		"no id":           {`{"schema_version":1,"customer":"b","total_cents":1}`, "schema"},
	} {
		_, err := d.Decode([]byte(tc.payload))
		if _, got := Classify(err); got != tc.class {
			t.Errorf("%s: class %q, want %q", name, got, tc.class)
		}
	}
}

func TestLenientDecoderReadsZeroWithoutError(t *testing.T) {
	d, _ := NewDecoder(0)
	e, err := d.Decode(golden(t, 3))
	if err != nil || e.Amount() != 0 {
		t.Fatalf("amount %d, err %v", e.Amount(), err)
	}
}
