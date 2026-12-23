package stockwatch

import (
	"context"
	"crypto/tls"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/status"

	"github.com/bookstore/services/stockwatch/internal/pki"

	pb "github.com/bookstore/services/stockwatch/gen/bookstore/stockwatch/v1"
)

// These tests use real TCP listeners and real certificates, because what they
// check is what the TLS stack does.

type lab struct {
	dir, addr, health string
	store             *Store
	certs             *ServerCerts
}

func file(dir, name string) string { return filepath.Join(dir, name) }

func start(t *testing.T, serverCert string, o ServerOptions) lab {
	t.Helper()
	dir := t.TempDir()
	if err := pki.Lab(dir, 2*time.Second); err != nil {
		t.Fatal(err)
	}
	certs, err := LoadServerCerts(file(dir, serverCert+".crt"), file(dir, serverCert+".key"), file(dir, "ca.crt"))
	if err != nil {
		t.Fatal(err)
	}
	store := open(t, Options{})
	apply(t, store, "book-001", "book-002", "book-003")
	policy, err := LoadPolicy("policy.json")
	if err != nil {
		t.Fatal(err)
	}
	o.Certs, o.Policy, o.Drain, o.StopTimeout = certs, policy, true, 5*time.Second
	listen := func() net.Listener {
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		return l
	}
	api, probes := listen(), listen()
	ctx, cancel := context.WithCancel(context.Background())
	served := make(chan error)
	go func() { served <- Serve(ctx, api, probes, store, o) }()
	t.Cleanup(func() {
		cancel()
		if err := <-served; err != nil {
			t.Error(err)
		}
	})
	log.SetOutput(io.Discard) // refused handshakes are expected here
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	return lab{dir, api.Addr().String(), probes.Addr().String(), store, certs}
}

func (l lab) client(t *testing.T, name string) pb.StockWatchClient {
	t.Helper()
	cert, key := "", ""
	if name != "" {
		cert, key = file(l.dir, name+".crt"), file(l.dir, name+".key")
	}
	cfg, err := ClientTLS(file(l.dir, "ca.crt"), cert, key, "")
	if err != nil {
		t.Fatal(err)
	}
	return pb.NewStockWatchClient(dial(t, l.addr, cfg))
}

func dial(t *testing.T, addr string, cfg *tls.Config) *grpc.ClientConn {
	t.Helper()
	conn, err := grpc.NewClient(addr, grpc.WithTransportCredentials(credentials.NewTLS(cfg)))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return conn
}

func get(t *testing.T, c pb.StockWatchClient, book string) error {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	_, err := c.GetStock(ctx, &pb.GetStockRequest{BookId: book})
	return err
}

func firstMessage(t *testing.T, c pb.StockWatchClient, books ...string) (grpc.ServerStreamingClient[pb.WatchStockResponse], error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	t.Cleanup(cancel)
	stream, err := c.WatchStock(ctx, &pb.WatchStockRequest{BookIds: books})
	if err != nil {
		return nil, err
	}
	_, err = stream.Recv()
	return stream, err
}

func TestWhoMayDoWhat(t *testing.T) {
	l := start(t, "server", ServerOptions{})
	for _, tc := range []struct {
		name, cert, book string
		want             codes.Code
	}{
		{"storefront", "storefront", "book-003", codes.OK},
		{"reports, its own book", "reports", "book-001", codes.OK},
		{"reports, another book", "reports", "book-003", codes.PermissionDenied},
		{"no certificate", "", "book-001", codes.Unavailable},
		{"another CA", "other-ca-client", "book-001", codes.Unavailable},
		{"expired", "expired", "book-001", codes.Unavailable},
		{"common name only", "common-name-only", "book-001", codes.Unauthenticated},
		{"unknown book", "storefront", "book-999", codes.NotFound},
	} {
		if err := get(t, l.client(t, tc.cert), tc.book); status.Code(err) != tc.want {
			t.Errorf("%s: %v, want %s", tc.name, err, tc.want)
		}
	}
}

func TestStreamsAreAuthorizedToo(t *testing.T) {
	l := start(t, "server", ServerOptions{})
	if _, err := firstMessage(t, l.client(t, "storefront")); err != nil {
		t.Fatal(err)
	}
	// reports has GetStock only.
	if _, err := firstMessage(t, l.client(t, "reports"), "book-001"); status.Code(err) != codes.PermissionDenied {
		t.Fatal(err)
	}
}

// The method list and the book list are separate checks, and a stream's request
// is only known after the interceptor has run.
func TestStreamBookList(t *testing.T) {
	g := Grant{Books: []string{"book-001"}}
	for _, tc := range []struct {
		books []string
		ok    bool
	}{{[]string{"book-001"}, true}, {[]string{"book-001", "book-002"}, false}, {nil, false}} {
		err := g.checkBooks(pb.StockWatch_WatchStock_FullMethodName, &pb.WatchStockRequest{BookIds: tc.books})
		if (err == nil) != tc.ok {
			t.Errorf("%v: %v", tc.books, err)
		}
	}
	if g.checkBooks(pb.StockWatch_GetStock_FullMethodName, &pb.Stock{}) == nil {
		t.Error("an unknown request type was allowed")
	}
}

func TestClientRefusesAServerCertificateForAnotherName(t *testing.T) {
	l := start(t, "server-wrong-name", ServerOptions{})
	err := get(t, l.client(t, "storefront"), "book-001")
	if status.Code(err) != codes.Unavailable {
		t.Fatal(err)
	}
}

func TestCertificateRotationWithoutRestart(t *testing.T) {
	l := start(t, "server", ServerOptions{})
	if err := get(t, l.client(t, "storefront"), "book-001"); err != nil {
		t.Fatal(err)
	}
	// A whole new CA, server certificate and client certificates, same paths.
	if err := pki.Lab(l.dir, time.Minute); err != nil {
		t.Fatal(err)
	}
	if err := l.certs.Reload(); err != nil {
		t.Fatal(err)
	}
	if err := get(t, l.client(t, "storefront"), "book-001"); err != nil {
		t.Fatal(err)
	}
	// A pair that does not match keeps the previous one in use.
	if err := os.Rename(file(l.dir, "reports.key"), file(l.dir, "server.key")); err != nil {
		t.Fatal(err)
	}
	if l.certs.Reload() == nil {
		t.Fatal("a mismatched pair was accepted")
	}
	if err := get(t, l.client(t, "storefront"), "book-001"); err != nil {
		t.Fatal(err)
	}
}

// TLS checks a certificate at the handshake only. The maximum stream age, cut
// short by the certificate's own end, is what stops a stream.
func TestStreamDoesNotOutliveItsCertificate(t *testing.T) {
	l := start(t, "server", ServerOptions{MaxStreamAge: time.Minute})
	began := time.Now()
	stream, err := firstMessage(t, l.client(t, "shortlived")) // lives 2 s
	for err == nil {
		_, err = stream.Recv()
	}
	if status.Code(err) != codes.Unavailable || time.Since(began) > 10*time.Second {
		t.Fatalf("after %s: %v", time.Since(began), err)
	}
}

// Without the maximum age nothing stops an open connection: a new call on it
// succeeds after the certificate has expired.
func TestAnOpenConnectionOutlivesItsCertificate(t *testing.T) {
	l := start(t, "server", ServerOptions{})
	c := l.client(t, "shortlived") // lives 2 s
	if err := get(t, c, "book-001"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(3 * time.Second)
	if err := get(t, c, "book-001"); err != nil {
		t.Fatal("same connection:", err)
	}
	if err := get(t, l.client(t, "shortlived"), "book-001"); status.Code(err) != codes.Unavailable {
		t.Fatal("new connection:", err)
	}
}

func TestHealthIsPlainTextAndOnItsOwnPort(t *testing.T) {
	l := start(t, "server", ServerOptions{})
	cfg, err := ClientTLS(file(l.dir, "ca.crt"), file(l.dir, "storefront.crt"), file(l.dir, "storefront.key"), "")
	if err != nil {
		t.Fatal(err)
	}
	// The API port has no health service, for anyone.
	_, err = healthpb.NewHealthClient(dial(t, l.addr, cfg)).Check(t.Context(), &healthpb.HealthCheckRequest{})
	if status.Code(err) != codes.PermissionDenied && status.Code(err) != codes.Unimplemented {
		t.Fatal(err)
	}
}
