package stockwatch

import (
	"crypto/tls"
	"crypto/x509"
	"errors"
	"log"
	"net"
	"os"
	"sync/atomic"

	"google.golang.org/grpc/credentials"
)

// ServerCerts holds the server's TLS material and reloads it from disk, so that
// a renewed certificate or a new CA bundle needs no restart.
type ServerCerts struct {
	certFile, keyFile, caFile string
	requireClient             bool
	current                   atomic.Pointer[tls.Config]
}

// LoadServerCerts reads the files. An empty caFile means TLS that does not ask
// the client for a certificate.
func LoadServerCerts(certFile, keyFile, caFile string) (*ServerCerts, error) {
	c := &ServerCerts{certFile: certFile, keyFile: keyFile, caFile: caFile, requireClient: caFile != ""}
	return c, c.Reload()
}

// Reload reads the files again. On an error the previous material stays in use:
// a half-written pair, or a certificate that does not match its key, must not
// take the server down.
func (c *ServerCerts) Reload() error {
	cert, err := tls.LoadX509KeyPair(c.certFile, c.keyFile)
	if err != nil {
		return err
	}
	cfg := &tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{cert},
		// gRPC adds "h2" to the outer config only. A config returned by
		// GetConfigForClient replaces that one, and gRPC clients refuse a
		// server that does not negotiate h2.
		NextProtos: []string{"h2"},
	}
	if c.requireClient {
		pool, err := certPool(c.caFile)
		if err != nil {
			return err
		}
		cfg.ClientAuth = tls.RequireAndVerifyClientCert
		cfg.ClientCAs = pool
	}
	c.current.Store(cfg)
	return nil
}

// Credentials returns gRPC transport credentials that use the newest material
// for each handshake and log the handshakes they refuse.
func (c *ServerCerts) Credentials() credentials.TransportCredentials {
	return loggedCredentials{credentials.NewTLS(&tls.Config{
		MinVersion: tls.VersionTLS13,
		GetConfigForClient: func(*tls.ClientHelloInfo) (*tls.Config, error) {
			return c.current.Load(), nil
		},
	})}
}

// loggedCredentials logs why a handshake failed. gRPC itself only reports that
// at its verbose level.
type loggedCredentials struct {
	credentials.TransportCredentials
}

func (l loggedCredentials) ServerHandshake(conn net.Conn) (net.Conn, credentials.AuthInfo, error) {
	c, info, err := l.TransportCredentials.ServerHandshake(conn)
	if err != nil {
		log.Printf("refused a handshake: %v", err)
	}
	return c, info, err
}

func (l loggedCredentials) Clone() credentials.TransportCredentials {
	return loggedCredentials{l.TransportCredentials.Clone()}
}

// ClientTLS builds a client's TLS config. certFile may be empty, for a client
// without a certificate. The pair is read at each handshake, so a renewed
// certificate is used by the next connection.
func ClientTLS(caFile, certFile, keyFile, serverName string) (*tls.Config, error) {
	pool, err := certPool(caFile)
	if err != nil {
		return nil, err
	}
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, RootCAs: pool, ServerName: serverName}
	if certFile != "" {
		// GetClientCertificate sends this certificate whatever CAs the server
		// names, so a wrong one is refused with a clear reason instead of being
		// left out silently.
		cfg.GetClientCertificate = func(*tls.CertificateRequestInfo) (*tls.Certificate, error) {
			cert, err := tls.LoadX509KeyPair(certFile, keyFile)
			return &cert, err
		}
	}
	return cfg, nil
}

func certPool(file string) (*x509.CertPool, error) {
	pem, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		return nil, errors.New(file + ": no certificate")
	}
	return pool, nil
}
