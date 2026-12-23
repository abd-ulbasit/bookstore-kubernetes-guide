package stockwatch

import (
	"context"
	"errors"
	"net"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/keepalive"
	"google.golang.org/grpc/reflection"

	pb "github.com/bookstore/services/stockwatch/gen/bookstore/stockwatch/v1"
)

// ServerOptions is what Serve needs besides the Store.
type ServerOptions struct {
	Certs        *ServerCerts
	Policy       Policy // nil is allowed only for TLS without client certificates
	MaxStreamAge time.Duration
	Reflection   bool
	// PingMinTime is the shortest interval between keepalive pings that a
	// client may use. gRPC's default is 5 minutes.
	PingMinTime time.Duration
	// Drain ends open streams on shutdown; StopTimeout bounds the wait.
	Drain       bool
	StopTimeout time.Duration
}

// Serve serves the API on api and, if health is not nil, the gRPC health
// checking protocol in plain text on health. The kubelet's gRPC probe does plain
// text by default and has no client certificate to present, so health has its
// own port with nothing else on it. Serve returns when
// ctx is done and both servers have stopped.
func Serve(ctx context.Context, api, healthLis net.Listener, store *Store, o ServerOptions) error {
	// Without a policy no interceptor runs, so every caller may do anything.
	if o.Policy == nil && o.Certs.requireClient {
		return errors.New("client certificates are required but there is no policy")
	}
	svc := NewService(store, o.MaxStreamAge)
	opts := []grpc.ServerOption{
		grpc.Creds(o.Certs.Credentials()),
		grpc.KeepaliveEnforcementPolicy(keepalive.EnforcementPolicy{MinTime: o.PingMinTime}),
	}
	if o.MaxStreamAge > 0 {
		// Ending a stream is not enough: the next one would reuse the same
		// connection and its old handshake. This closes the connection too.
		opts = append(opts, grpc.KeepaliveParams(keepalive.ServerParameters{
			MaxConnectionAge: o.MaxStreamAge, MaxConnectionAgeGrace: o.MaxStreamAge,
		}))
	}
	if o.Policy != nil {
		opts = append(opts, grpc.ChainUnaryInterceptor(o.Policy.Unary), grpc.ChainStreamInterceptor(o.Policy.Stream))
	}
	server := grpc.NewServer(opts...)
	pb.RegisterStockWatchServer(server, svc)
	if o.Reflection {
		reflection.Register(server)
	}

	probes, checks := grpc.NewServer(), health.NewServer()
	healthpb.RegisterHealthServer(probes, checks)
	errs := make(chan error, 2)
	running := 1
	go func() { errs <- server.Serve(api) }()
	if healthLis != nil {
		running++
		go func() { errs <- probes.Serve(healthLis) }()
	}

	var err error
	select {
	case <-ctx.Done():
	case err = <-errs:
		running--
	}
	checks.Shutdown() // report NOT_SERVING before anything closes
	if o.Drain {
		svc.Drain()
	}
	stopped := make(chan struct{})
	go func() {
		server.GracefulStop() // waits for every call, streams included
		close(stopped)
	}()
	var timeout <-chan time.Time // nil, so it never fires, without StopTimeout
	if o.StopTimeout > 0 {
		timeout = time.After(o.StopTimeout)
	}
	select {
	case <-stopped:
	case <-timeout:
		server.Stop() // closes the connections; GracefulStop then returns
		<-stopped
	}
	probes.Stop()
	for range running {
		if e := <-errs; e != nil && !errors.Is(e, grpc.ErrServerStopped) {
			err = errors.Join(err, e)
		}
	}
	return err
}
