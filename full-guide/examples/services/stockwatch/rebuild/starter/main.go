// The starting point of the rebuild exercise: a watcher that reconnects when
// its stream ends, and loses changes each time it does. Fix it so that
// rebuild/check.sh passes.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"

	"github.com/bookstore/services/stockwatch"
	pb "github.com/bookstore/services/stockwatch/gen/bookstore/stockwatch/v1"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:7443", "server address")
	certs := flag.String("certs", "certs", "directory with ca.crt and storefront.crt and .key")
	flag.Parse()
	cfg, err := stockwatch.ClientTLS(*certs+"/ca.crt", *certs+"/storefront.crt", *certs+"/storefront.key", "")
	if err != nil {
		log.Fatal(err)
	}
	conn, err := grpc.NewClient(*addr, grpc.WithTransportCredentials(credentials.NewTLS(cfg)))
	if err != nil {
		log.Fatal(err)
	}
	defer conn.Close()
	client := pb.NewStockWatchClient(conn)
	for {
		err := watch(client)
		log.Printf("stream ended: %v", err)
		time.Sleep(time.Second)
	}
}

// watch prints "BOOK REVISION" for each change until the stream ends. That is
// the output check.sh reads.
func watch(client pb.StockWatchClient) error {
	stream, err := client.WatchStock(context.Background(), &pb.WatchStockRequest{})
	if err != nil {
		return err
	}
	for {
		resp, err := stream.Recv()
		if err != nil {
			return err
		}
		fmt.Println(resp.GetStock().GetBookId(), resp.GetStock().GetRevision())
	}
}
