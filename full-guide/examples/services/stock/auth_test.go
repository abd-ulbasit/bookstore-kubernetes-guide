package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

// issuerFor makes a key for one test and the verifier that trusts it.
func issuerFor(t testing.TB) (*verifier, func(jwt.MapClaims) string, ed25519.PublicKey) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKIXPublicKey(public)
	if err != nil {
		t.Fatal(err)
	}
	v, err := newVerifier(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der}))
	if err != nil {
		t.Fatal(err)
	}
	sign := func(c jwt.MapClaims) string {
		s, err := jwt.NewWithClaims(jwt.SigningMethodEdDSA, c).SignedString(private)
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	return v, sign, public
}

func goodClaims(tenant string) jwt.MapClaims {
	return jwt.MapClaims{"iss": issuer, "aud": audience, "sub": "ana", "tenant": tenant,
		"exp": time.Now().Add(time.Hour).Unix()}
}

func TestOnlyAGoodTokenIsAccepted(t *testing.T) {
	v, sign, public := issuerFor(t)
	with := func(k string, val any) jwt.MapClaims {
		c := goodClaims("north")
		if val == nil {
			delete(c, k)
		} else {
			c[k] = val
		}
		return c
	}
	// The classic substitution: the public key used as an HMAC secret.
	hmac, err := jwt.NewWithClaims(jwt.SigningMethodHS256, goodClaims("north")).SignedString([]byte(public))
	if err != nil {
		t.Fatal(err)
	}
	none, err := jwt.NewWithClaims(jwt.SigningMethodNone, goodClaims("north")).SignedString(jwt.UnsafeAllowNoneSignatureType)
	if err != nil {
		t.Fatal(err)
	}
	for name, token := range map[string]string{
		"expired":      sign(with("exp", time.Now().Add(-time.Minute).Unix())),
		"no expiry":    sign(with("exp", nil)),
		"other issuer": sign(with("iss", "https://elsewhere.example")),
		"other aud":    sign(with("aud", "billing")),
		"no tenant":    sign(with("tenant", nil)),
		"HS256":        hmac,
		"unsigned":     none,
		"no token":     "",
	} {
		r := httptest.NewRequest("GET", "/", nil)
		r.Header.Set("Authorization", "Bearer "+token)
		if _, err := v.verify(r); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	r := httptest.NewRequest("GET", "/", nil)
	r.Header.Set("Authorization", "Bearer "+sign(goodClaims("north")))
	if who, err := v.verify(r); err != nil || who.Tenant != "north" {
		t.Fatalf("good token: %v %v", who, err)
	}
}
