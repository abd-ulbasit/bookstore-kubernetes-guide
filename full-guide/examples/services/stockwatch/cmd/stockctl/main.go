// Command stockctl is the client of the stock watch.
//
//	stockctl [flags] get BOOK
//	stockctl [flags] watch [BOOK...]
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"time"

	"google.golang.org/genproto/googleapis/rpc/errdetails"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/keepalive"
	"google.golang.org/grpc/status"

	"github.com/bookstore/services/stockwatch"
	pb "github.com/bookstore/services/stockwatch/gen/bookstore/stockwatch/v1"
)

var (
	addr       = flag.String("addr", "127.0.0.1:7443", "server address")
	certDir    = flag.String("certs", "certs", "directory with ca.crt and the client certificates")
	as         = flag.String("as", "storefront", "name of the client certificate; empty sends none")
	caName     = flag.String("ca", "ca", "CA that must have signed the server's certificate")
	serverName = flag.String("server-name", "", "name the server's certificate must be for; default the host of -addr")
	timeout    = flag.Duration("timeout", 3*time.Second, "deadline of get")
	resume     = flag.String("resume", "", "resume token")
	duration   = flag.Duration("for", 5*time.Second, "watch for this long, then cancel")
	stall      = flag.Duration("stall", 0, "stop reading for this long after the first message")
	summary    = flag.Bool("summary", false, "print one line of totals instead of each message")
	ping       = flag.Duration("ping", 0, "send a keepalive ping after this much silence (10s or more)")
	showTokens = flag.Bool("tokens", false, "print the resume token of each message")
)

// Only GetStock is retried: asking twice is harmless. A watch is not retried
// by gRPC, because only the caller knows which token it has processed.
const serviceConfig = `{"methodConfig":[{
  "name":[{"service":"bookstore.stockwatch.v1.StockWatch","method":"GetStock"}],
  "retryPolicy":{"maxAttempts":3,"initialBackoff":"0.1s","maxBackoff":"1s",
    "backoffMultiplier":2,"retryableStatusCodes":["UNAVAILABLE"]}}]}`

func main() {
	flag.Parse()
	if err := run(flag.Args()); err != nil {
		st := status.Convert(err)
		fmt.Printf("error: %s: %s\n", st.Code(), st.Message())
		for _, d := range st.Details() {
			if info, ok := d.(*errdetails.ErrorInfo); ok {
				fmt.Printf("  reason=%s %v\n", info.GetReason(), info.GetMetadata())
			}
		}
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: stockctl [flags] get BOOK | watch [BOOK...]")
	}
	file := func(n string) string { return filepath.Join(*certDir, n) }
	cert, key := "", ""
	if *as != "" {
		cert, key = file(*as+".crt"), file(*as+".key")
	}
	tlsConfig, err := stockwatch.ClientTLS(file(*caName+".crt"), cert, key, *serverName)
	if err != nil {
		return err
	}
	opts := []grpc.DialOption{
		grpc.WithTransportCredentials(credentials.NewTLS(tlsConfig)),
		grpc.WithDefaultServiceConfig(serviceConfig),
	}
	if *ping > 0 {
		opts = append(opts, grpc.WithKeepaliveParams(keepalive.ClientParameters{Time: *ping}))
	}
	if *stall > 0 {
		// A fixed window. Without it gRPC grows the window while data flows
		// fast, and the server notices a stopped reader much later.
		opts = append(opts, grpc.WithStaticStreamWindowSize(65535), grpc.WithStaticConnWindowSize(65535))
	}
	conn, err := grpc.NewClient(*addr, opts...)
	if err != nil {
		return err
	}
	defer conn.Close()
	client := pb.NewStockWatchClient(conn)

	switch args[0] {
	case "get":
		if len(args) != 2 {
			return errors.New("get needs one book")
		}
		ctx, cancel := context.WithTimeout(context.Background(), *timeout)
		defer cancel()
		resp, err := client.GetStock(ctx, &pb.GetStockRequest{BookId: args[1]})
		if err != nil {
			return err
		}
		fmt.Println(line(resp.GetStock()))
		return nil
	case "watch":
		return watch(client, args[1:])
	}
	return fmt.Errorf("unknown command %q", args[0])
}

func line(s *pb.Stock) string {
	quantity := "not-counted"
	if s.Quantity != nil {
		quantity = fmt.Sprint(s.GetQuantity())
	}
	return fmt.Sprintf("%s quantity=%s %s revision=%d", s.GetBookId(), quantity,
		s.GetAvailability().String()[len("AVAILABILITY_"):], s.GetRevision())
}

// totals is what -summary reports about one stream.
type totals struct {
	messages, skipped int
	silence           time.Duration // the longest wait for the next message
	revision          map[string]uint64
	last              time.Time
}

func (t *totals) add(s *pb.Stock) {
	now := time.Now()
	t.silence = max(t.silence, now.Sub(t.last))
	t.last = now
	t.messages++
	if before := t.revision[s.GetBookId()]; before > 0 && s.GetRevision() > before+1 {
		t.skipped += int(s.GetRevision() - before - 1)
	}
	t.revision[s.GetBookId()] = s.GetRevision()
}

func watch(client pb.StockWatchClient, books []string) error {
	ctx, cancel := context.WithTimeout(context.Background(), *duration)
	defer cancel()
	start := time.Now()
	stream, err := client.WatchStock(ctx, &pb.WatchStockRequest{BookIds: slices.Clone(books), ResumeToken: *resume})
	if err != nil {
		return err
	}
	t := totals{revision: map[string]uint64{}, last: start}
	token := ""
	for {
		resp, err := stream.Recv()
		if err != nil {
			if *summary {
				t.silence = max(t.silence, time.Since(t.last))
				fmt.Printf("received=%d skipped_revisions=%d longest_silence=%.1fs\n",
					t.messages, t.skipped, t.silence.Seconds())
			}
			if t.messages > 0 {
				fmt.Printf("stream ended after %.0fs; last token %s\n", time.Since(start).Seconds(), token)
			}
			// The server has the same deadline and may end the stream just
			// before this side's timer fires.
			if errors.Is(err, io.EOF) || ctx.Err() != nil || status.Code(err) == codes.DeadlineExceeded {
				return nil // -for has passed
			}
			return err
		}
		t.add(resp.GetStock())
		if resp.GetResumeToken() != "" {
			token = resp.GetResumeToken()
		}
		switch {
		case *summary:
		case *showTokens:
			fmt.Println(line(resp.GetStock()), "token="+resp.GetResumeToken())
		default:
			fmt.Println(line(resp.GetStock()))
		}
		if *stall > 0 && t.messages == 1 {
			fmt.Printf("not reading for %s\n", *stall)
			time.Sleep(*stall)
		}
	}
}
