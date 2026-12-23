package stockwatch

import (
	"context"
	"crypto/tls"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/credentials/insecure"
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
	stop              func() // cancels Serve and waits for it to return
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
	o.Certs = certs
	if o.Policy == nil {
		if o.Policy, err = LoadPolicy("policy.json"); err != nil {
			t.Fatal(err)
		}
	}
	// A caller that sets StopTimeout chooses Drain as well.
	if o.StopTimeout == 0 {
		o.Drain, o.StopTimeout = true, 5*time.Second
	}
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
	stop := sync.OnceFunc(func() {
		cancel()
		select {
		case err := <-served:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(5 * time.Second):
			t.Error("Serve did not return")
		}
	})
	t.Cleanup(stop)
	log.SetOutput(io.Discard) // refused handshakes are expected here
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	return lab{dir, api.Addr().String(), probes.Addr().String(), store, certs, stop}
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
	// The grant lets storefront through the interceptor, so that the answer
	// shows what is registered on the API port and not what the policy says.
	l := start(t, "server", ServerOptions{Policy: Policy{
		pki.Storefront: {Methods: []string{healthpb.Health_Check_FullMethodName}},
	}})
	cfg, err := ClientTLS(file(l.dir, "ca.crt"), file(l.dir, "storefront.crt"), file(l.dir, "storefront.key"), "")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	_, err = healthpb.NewHealthClient(dial(t, l.addr, cfg)).Check(ctx, &healthpb.HealthCheckRequest{})
	if status.Code(err) != codes.Unimplemented {
		t.Fatal("API port:", err)
	}

	plain, err := grpc.NewClient(l.health, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = plain.Close() })
	resp, err := healthpb.NewHealthClient(plain).Check(ctx, &healthpb.HealthCheckRequest{})
	if err != nil || resp.GetStatus() != healthpb.HealthCheckResponse_SERVING {
		t.Fatal("health port:", resp, err)
	}
}

// The book list holds for a stream as it does for a unary call.
func TestAStreamHonoursTheBookList(t *testing.T) {
	l := start(t, "server", ServerOptions{Policy: Policy{pki.Reports: {
		Methods: []string{pb.StockWatch_GetStock_FullMethodName, pb.StockWatch_WatchStock_FullMethodName},
		Books:   []string{"book-001"},
	}}})
	c := l.client(t, "reports")
	if _, err := firstMessage(t, c, "book-001"); err != nil {
		t.Fatal(err)
	}
	for _, books := range [][]string{{"book-002"}, {"book-001", "book-002"}, nil} {
		if _, err := firstMessage(t, c, books...); status.Code(err) != codes.PermissionDenied {
			t.Errorf("%v: %v", books, err)
		}
	}
}

// The maximum age closes the connection too, so a later call has to make a new
// handshake, and an expired certificate fails it.
func TestTheMaximumAgeForcesANewHandshake(t *testing.T) {
	l := start(t, "server", ServerOptions{MaxStreamAge: time.Second})
	c := l.client(t, "shortlived") // lives 2 s
	if err := get(t, c, "book-001"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(3 * time.Second)
	if err := get(t, c, "book-001"); status.Code(err) != codes.Unavailable {
		t.Fatal("after the maximum age:", err)
	}
}

func TestNoNewWatchAfterTheCertificateExpired(t *testing.T) {
	l := start(t, "server", ServerOptions{MaxStreamAge: time.Minute})
	c := l.client(t, "shortlived") // lives 2 s
	if err := get(t, c, "book-001"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(3 * time.Second)
	// The connection is still open, and a unary call on it shows that.
	if err := get(t, c, "book-001"); err != nil {
		t.Fatal("same connection:", err)
	}
	// firstMessage fails unless the stream ends before sending anything.
	if _, err := firstMessage(t, c); status.Code(err) != codes.Unavailable {
		t.Fatal(err)
	}
}

// A watch that is not drained holds GracefulStop, so StopTimeout has to end it.
func TestStopTimeoutBoundsTheShutdown(t *testing.T) {
	l := start(t, "server", ServerOptions{Drain: false, StopTimeout: 100 * time.Millisecond})
	if _, err := firstMessage(t, l.client(t, "storefront")); err != nil {
		t.Fatal(err)
	}
	l.stop()
}

// A policy file holding "null" must not turn authorization off.
func TestNoPolicyIsRefused(t *testing.T) {
	path := filepath.Join(t.TempDir(), "policy.json")
	if err := os.WriteFile(path, []byte("null"), 0o600); err != nil {
		t.Fatal(err)
	}
	if p, err := LoadPolicy(path); err == nil {
		t.Fatalf("LoadPolicy gave %v", p)
	}
	l := start(t, "server", ServerOptions{})
	err := Serve(t.Context(), nil, nil, l.store, ServerOptions{Certs: l.certs})
	if err == nil {
		t.Fatal("Serve accepted client certificates without a policy")
	}
}
