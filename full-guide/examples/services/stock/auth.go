package main

import (
	"crypto/ed25519"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"net/http"
	"strings"

	"github.com/golang-jwt/jwt/v5"
)

const (
	issuer   = "https://issuer.bookstore.example"
	audience = "stock"
)

// caller is who a request is from. It comes from a verified token only, never
// from a header, a query parameter or the body.
type caller struct{ Tenant, Subject string }

type claims struct {
	Tenant string `json:"tenant"`
	jwt.RegisteredClaims
}

type verifier struct {
	key    ed25519.PublicKey
	parser *jwt.Parser
}

func newVerifier(publicKeyPEM []byte) (*verifier, error) {
	block, _ := pem.Decode(publicKeyPEM)
	if block == nil {
		return nil, errors.New("no PEM block in the public key")
	}
	parsed, err := x509.ParsePKIXPublicKey(block.Bytes)
	if err != nil {
		return nil, err
	}
	key, ok := parsed.(ed25519.PublicKey)
	if !ok {
		return nil, errors.New("the public key is not Ed25519")
	}
	return &verifier{key: key, parser: jwt.NewParser(
		// The algorithm is chosen here, not by the token's header.
		jwt.WithValidMethods([]string{"EdDSA"}),
		jwt.WithIssuer(issuer),
		jwt.WithAudience(audience),
		jwt.WithExpirationRequired(),
	)}, nil
}

func (v *verifier) verify(r *http.Request) (caller, error) {
	raw, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		return caller{}, errors.New("no bearer token")
	}
	var c claims
	if _, err := v.parser.ParseWithClaims(raw, &c, func(*jwt.Token) (any, error) { return v.key, nil }); err != nil {
		return caller{}, err
	}
	if c.Tenant == "" || c.Subject == "" {
		return caller{}, errors.New("token without tenant or subject")
	}
	return caller{Tenant: c.Tenant, Subject: c.Subject}, nil
}
