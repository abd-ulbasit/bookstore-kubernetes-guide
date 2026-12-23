package main

import (
	"encoding/base64"
	"testing"
	"time"
)

func TestCursorRoundTripAndRefusals(t *testing.T) {
	want := cursor{Created: time.UnixMicro(1750000000123456).UTC(), ID: 42}
	got, err := decodeCursor(want.encode())
	if err != nil || got != want {
		t.Fatalf("got %v %v, want %v", got, err, want)
	}
	b64 := base64.RawURLEncoding.EncodeToString
	for _, bad := range []string{"", "not base64!", b64([]byte("1")), b64([]byte("1.0")), b64([]byte("-1.5")),
		b64([]byte("+1.5")), b64([]byte("01.5")), b64([]byte("1.5;DROP TABLE orders")),
		b64([]byte("999999999999999999.1")), want.encode() + "\n"} {
		if _, err := decodeCursor(bad); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

// FuzzDecodeCursor: whatever a caller sends, decoding does not panic, and a
// value that is accepted is exactly the value the service would have sent.
func FuzzDecodeCursor(f *testing.F) {
	f.Add(cursor{Created: time.UnixMicro(1750000000123456), ID: 7}.encode())
	f.Add("MS4x")
	f.Add("%%%")
	f.Fuzz(func(t *testing.T, s string) {
		c, err := decodeCursor(s)
		if err == nil && (c.encode() != s || c.ID < 1) {
			t.Fatalf("accepted %q as %v", s, c)
		}
	})
}
