package pki

import (
	"net"
	"time"
)

// SPIFFE-style names for the two clients of the lab.
const (
	Storefront = "spiffe://bookstore.example/ns/shop/sa/storefront"
	Reports    = "spiffe://bookstore.example/ns/shop/sa/reports"
)

// Lab writes every certificate the chapter uses into dir. short is the lifetime
// of the certificate "shortlived", which expires while a stream is open.
func Lab(dir string, short time.Duration) error {
	ca, err := NewCA(dir, "ca")
	if err != nil {
		return err
	}
	other, err := NewCA(dir, "other-ca")
	if err != nil {
		return err
	}
	server := Leaf{
		CommonName: "stockwatch", Server: true, Lifetime: time.Hour,
		DNS: []string{"localhost", "stockwatch"}, IPs: []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	wrongName := Leaf{CommonName: "payments", Server: true, Lifetime: time.Hour, DNS: []string{"payments"}}
	client := func(uri string, life time.Duration) Leaf {
		return Leaf{CommonName: "storefront", URI: uri, Lifetime: life}
	}
	leaves := []struct {
		ca   *CA
		name string
		leaf Leaf
	}{
		{ca, "server", server},
		{ca, "server-next", server}, // for the rotation: same names, new key
		{ca, "server-wrong-name", wrongName},
		{ca, "storefront", client(Storefront, time.Hour)},
		// The common name still says storefront: only the URI counts.
		{ca, "reports", client(Reports, time.Hour)},
		{ca, "common-name-only", client("", time.Hour)},
		{ca, "expired", client(Storefront, -time.Minute)},
		{ca, "shortlived", client(Storefront, short)},
		{other, "other-ca-client", client(Storefront, time.Hour)},
	}
	for _, l := range leaves {
		if err := l.ca.Issue(dir, l.name, l.leaf); err != nil {
			return err
		}
	}
	return nil
}
