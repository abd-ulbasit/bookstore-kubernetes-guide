// Command token signs a short-lived token for the lab. A real issuer is an
// identity provider; the service holds only the public key either way.
package main

import (
	"crypto/x509"
	"encoding/pem"
	"flag"
	"fmt"
	"log"
	"os"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

func main() {
	keyFile := flag.String("key", "", "Ed25519 private key, PKCS#8 PEM")
	tenant := flag.String("tenant", "north", "tenant claim")
	sub := flag.String("sub", "ana", "subject")
	iss := flag.String("iss", "https://issuer.bookstore.example", "issuer")
	aud := flag.String("aud", "stock", "audience")
	ttl := flag.Duration("ttl", time.Hour, "lifetime; negative makes an expired token")
	flag.Parse()
	raw, err := os.ReadFile(*keyFile)
	if err != nil {
		log.Fatal(err)
	}
	block, _ := pem.Decode(raw)
	if block == nil {
		log.Fatal("no PEM block")
	}
	key, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		log.Fatal(err)
	}
	signed, err := jwt.NewWithClaims(jwt.SigningMethodEdDSA, jwt.MapClaims{
		"iss": *iss, "aud": *aud, "sub": *sub, "tenant": *tenant,
		"exp": time.Now().Add(*ttl).Unix(),
	}).SignedString(key)
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println(signed)
}
