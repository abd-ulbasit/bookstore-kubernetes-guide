package stockwatch

import (
	"context"
	"errors"
	"sync"
	"time"

	"google.golang.org/genproto/googleapis/rpc/errdetails"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/timestamppb"

	pb "github.com/bookstore/services/stockwatch/gen/bookstore/stockwatch/v1"
)

// LowStock is the quantity at and below which a book counts as running low.
const LowStock = 10

// Service implements the StockWatch contract on a Store.
type Service struct {
	pb.UnimplementedStockWatchServer

	Store *Store
	// MaxStreamAge ends every stream after this long, or when the client's
	// certificate expires if that is sooner. Zero means a stream may live for
	// ever, long after the certificate it was opened with.
	MaxStreamAge time.Duration

	drainOnce sync.Once
	draining  chan struct{}
}

// NewService returns a Service on store.
func NewService(store *Store, maxStreamAge time.Duration) *Service {
	return &Service{Store: store, MaxStreamAge: maxStreamAge, draining: make(chan struct{})}
}

// Drain asks every open stream to end. A watch never ends by itself, so without
// this GracefulStop waits for as long as the clients stay.
func (s *Service) Drain() { s.drainOnce.Do(func() { close(s.draining) }) }

// GetStock returns the current stock of one book.
func (s *Service) GetStock(_ context.Context, req *pb.GetStockRequest) (*pb.GetStockResponse, error) {
	c, ok := s.Store.Get(req.GetBookId())
	if !ok {
		return nil, status.Errorf(codes.NotFound, "no book %q", req.GetBookId())
	}
	return &pb.GetStockResponse{Stock: toProto(c)}, nil
}

// WatchStock streams the stock to one client.
func (s *Service) WatchStock(req *pb.WatchStockRequest, stream grpc.ServerStreamingServer[pb.WatchStockResponse]) error {
	ctx := stream.Context()
	if age := s.MaxStreamAge; age > 0 {
		deadline := time.Now().Add(age)
		if id, ok := identityFromContext(ctx); ok && id.NotAfter.Before(deadline) {
			deadline = id.NotAfter
		}
		var cancel context.CancelFunc
		ctx, cancel = context.WithDeadlineCause(ctx, deadline, errTooOld)
		defer cancel()
	}
	return s.watch(ctx, req, func(m Message) error {
		return stream.Send(&pb.WatchStockResponse{Stock: toProto(m.Change), ResumeToken: m.Token})
	})
}

var errTooOld = errors.New("maximum stream age reached")

// watch is the stream without gRPC, so that tests can control time and Send.
func (s *Service) watch(ctx context.Context, req *pb.WatchStockRequest, send func(Message) error) error {
	// A new stream on an old connection may already be past its deadline.
	if err := ended(ctx); err != nil {
		return err
	}
	sub, backlog, err := s.Store.Subscribe(req.GetBookIds(), req.GetResumeToken(), send)
	switch {
	case errors.Is(err, errBadToken):
		return status.Error(codes.InvalidArgument, err.Error())
	case errors.Is(err, errTokenExpired):
		return withReason(codes.OutOfRange, err.Error()+": watch again without a token", "TOKEN_EXPIRED", nil)
	case err != nil:
		return err
	}
	defer s.Store.Unsubscribe(sub)

	last := req.GetResumeToken() // how far this stream has sent
	deliver := func(m Message) error {
		if err := send(m); err != nil {
			return err
		}
		if m.Token != "" {
			last = m.Token
		}
		return nil
	}
	for _, m := range backlog {
		if err := ended(ctx); err != nil {
			return err
		}
		if err := deliver(m); err != nil {
			return err
		}
	}
	for {
		select {
		case <-ctx.Done():
			return ended(ctx)
		case <-s.draining:
			return status.Error(codes.Unavailable, "server is shutting down: reconnect and resume")
		case <-sub.Ready():
		}
		batch, err := s.Store.Take(sub)
		if err != nil {
			// The token is a hint. The client resumes from the last token it
			// processed, which is never later than this one.
			return withReason(codes.ResourceExhausted, err.Error()+": resume to catch up",
				"SLOW_CONSUMER", map[string]string{"resume_token": last})
		}
		for _, c := range batch {
			if err := ended(ctx); err != nil {
				return err
			}
			if err := deliver(Message{c, s.Store.Token(c.Seq)}); err != nil {
				return err
			}
		}
	}
}

// ended returns the status that ends a stream whose context is done, or nil.
func ended(ctx context.Context) error {
	switch {
	case ctx.Err() == nil:
		return nil
	case errors.Is(context.Cause(ctx), errTooOld):
		return status.Error(codes.Unavailable, errTooOld.Error()+": reconnect and resume")
	}
	return status.FromContextError(ctx.Err()).Err() // cancelled or past its deadline
}

// withReason attaches a machine-readable reason, so that no client has to match
// on the message text.
func withReason(code codes.Code, msg, reason string, metadata map[string]string) error {
	st := status.New(code, msg)
	detailed, err := st.WithDetails(&errdetails.ErrorInfo{
		Reason: reason, Domain: "stockwatch.bookstore.example", Metadata: metadata,
	})
	if err != nil {
		return st.Err()
	}
	return detailed.Err()
}

func toProto(c Change) *pb.Stock {
	s := &pb.Stock{
		BookId:    c.Book,
		Quantity:  c.Quantity,
		Revision:  c.Revision,
		ChangedAt: timestamppb.New(c.At),
	}
	switch {
	case c.Quantity == nil: // UNSPECIFIED
	case *c.Quantity == 0:
		s.Availability = pb.Availability_AVAILABILITY_SOLD_OUT
	case *c.Quantity <= LowStock:
		s.Availability = pb.Availability_AVAILABILITY_LOW_STOCK
	default:
		s.Availability = pb.Availability_AVAILABILITY_IN_STOCK
	}
	return s
}
