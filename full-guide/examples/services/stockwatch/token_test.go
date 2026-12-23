package stockwatch

import "testing"

func TestTokenRoundTrip(t *testing.T) {
	want := token{epoch: 7, seq: 1 << 40}
	got, err := parseToken(want.String())
	if err != nil || got != want {
		t.Fatalf("parseToken = %+v, %v; want %+v", got, err, want)
	}
}

// The token is the only input a client chooses freely. Whatever it sends, the
// server must not panic, and only one spelling may name a position.
func FuzzParseToken(f *testing.F) {
	for _, s := range []string{"", "x", token{1, 2}.String(), "AQAAAAAAAAABAAAAAAAAAAI=", "%%%%%%%%%%%%%%%%%%%%%%%"} {
		f.Add(s)
	}
	f.Fuzz(func(t *testing.T, s string) {
		tok, err := parseToken(s)
		if err == nil && tok.String() != s {
			t.Fatalf("%q was accepted and prints as %q", s, tok.String())
		}
	})
}
