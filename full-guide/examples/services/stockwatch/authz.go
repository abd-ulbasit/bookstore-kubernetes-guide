package stockwatch

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"strings"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/peer"
	"google.golang.org/grpc/status"

	pb "github.com/bookstore/services/stockwatch/gen/bookstore/stockwatch/v1"
)

// Identity is who a verified client certificate says is calling.
type Identity struct {
	URI      string // the certificate's only URI SAN
	NotAfter time.Time
}

// identityFromContext trusts only a chain that the TLS stack verified against
// our CA. It reads the URI SAN and never the common name, which is free text.
// Exactly one URI is required, as in an X.509-SVID, so that there is no choice
// to make about which of several names counts.
func identityFromContext(ctx context.Context) (Identity, bool) {
	p, ok := peer.FromContext(ctx)
	if !ok {
		return Identity{}, false
	}
	info, ok := p.AuthInfo.(credentials.TLSInfo)
	if !ok || len(info.State.VerifiedChains) == 0 {
		return Identity{}, false
	}
	leaf := info.State.VerifiedChains[0][0]
	if len(leaf.URIs) != 1 {
		return Identity{}, false
	}
	return Identity{URI: leaf.URIs[0].String(), NotAfter: leaf.NotAfter}, true
}

// Grant is what one identity may do. Anything not listed is refused.
type Grant struct {
	Methods []string `json:"methods"` // full method names
	Books   []string `json:"books"`   // book ids, or "*" for every book
}

// Policy maps an identity's URI to its Grant.
type Policy map[string]Grant

// LoadPolicy reads a Policy from a JSON file.
func LoadPolicy(path string) (Policy, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var p Policy
	dec := json.NewDecoder(strings.NewReader(string(b)))
	dec.DisallowUnknownFields() // a misspelt key must not become an empty grant
	if err := dec.Decode(&p); err != nil {
		return nil, err
	}
	// The document "null" decodes without an error and leaves no policy.
	if p == nil {
		return nil, errors.New(path + ": no policy")
	}
	return p, nil
}

// authorize returns the caller's Grant if it may call method at all.
func (p Policy) authorize(ctx context.Context, method string) (Grant, error) {
	id, ok := identityFromContext(ctx)
	if !ok {
		return Grant{}, status.Error(codes.Unauthenticated, "the client certificate needs exactly one URI SAN")
	}
	g := p[id.URI]
	if !slices.Contains(g.Methods, method) {
		return Grant{}, status.Errorf(codes.PermissionDenied, "%s may not call %s", id.URI, method)
	}
	return g, nil
}

// checkBooks applies the book list to the request message. A StockWatch request
// type that this function does not know is refused.
func (g Grant) checkBooks(method string, req any) error {
	var books []string
	switch r := req.(type) {
	case *pb.GetStockRequest:
		books = []string{r.GetBookId()}
	case *pb.WatchStockRequest:
		books = r.GetBookIds()
	default:
		if strings.HasPrefix(method, "/"+pb.StockWatch_ServiceDesc.ServiceName+"/") {
			return status.Error(codes.PermissionDenied, "no rule for this request type")
		}
		return nil
	}
	if slices.Contains(g.Books, "*") {
		return nil
	}
	if len(books) == 0 {
		return status.Error(codes.PermissionDenied, "not allowed to ask for every book")
	}
	for _, b := range books {
		if !slices.Contains(g.Books, b) {
			return status.Errorf(codes.PermissionDenied, "not allowed to see %q", b)
		}
	}
	return nil
}

// Unary authorizes every unary call.
func (p Policy) Unary(ctx context.Context, req any, info *grpc.UnaryServerInfo, next grpc.UnaryHandler) (any, error) {
	g, err := p.authorize(ctx, info.FullMethod)
	if err != nil {
		return nil, err
	}
	if err := g.checkBooks(info.FullMethod, req); err != nil {
		return nil, err
	}
	return next(ctx, req)
}

// Stream authorizes every streaming call. The interceptor runs before the
// request has been read, so the book check wraps RecvMsg.
func (p Policy) Stream(srv any, ss grpc.ServerStream, info *grpc.StreamServerInfo, next grpc.StreamHandler) error {
	g, err := p.authorize(ss.Context(), info.FullMethod)
	if err != nil {
		return err
	}
	return next(srv, &checkedStream{ss, g, info.FullMethod})
}

type checkedStream struct {
	grpc.ServerStream
	grant  Grant
	method string
}

func (s *checkedStream) RecvMsg(m any) error {
	if err := s.ServerStream.RecvMsg(m); err != nil {
		return err
	}
	return s.grant.checkBooks(s.method, m)
}
