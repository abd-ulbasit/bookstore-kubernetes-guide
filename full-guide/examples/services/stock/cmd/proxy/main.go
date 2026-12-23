// Command proxy passes each request to the service and, for chosen requests,
// throws the answer away and closes the connection. The service has done its
// work; the caller cannot know.
package main

import (
	"flag"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"sync/atomic"
	"time"
)

func main() {
	listen := flag.String("listen", ":8081", "address to listen on")
	target := flag.String("target", "http://p20-02-stock:8080", "service")
	every := flag.Int64("every", 0, "drop every Nth answer; 0 drops the first one only")
	flag.Parse()
	u, err := url.Parse(*target)
	if err != nil {
		log.Fatal(err)
	}
	var n atomic.Int64
	// A new upstream connection for each request: Go's client would otherwise
	// send a request with an Idempotency-Key again by itself when a reused
	// connection fails, and the lab counts every send.
	upstream := http.DefaultTransport.(*http.Transport).Clone()
	upstream.DisableKeepAlives = true
	proxy := &httputil.ReverseProxy{
		Rewrite:   func(r *httputil.ProxyRequest) { r.SetURL(u) },
		Transport: upstream,
		// Runs after the service has answered, so the write has happened.
		ModifyResponse: func(res *http.Response) error {
			if i := n.Add(1); (*every == 0 && i == 1) || (*every > 0 && i%*every == 0) {
				log.Printf("answer %d (status %d) dropped", i, res.StatusCode)
				panic(http.ErrAbortHandler) // close the connection, send nothing
			}
			return nil
		},
	}
	srv := &http.Server{Addr: *listen, Handler: proxy, ReadHeaderTimeout: 2 * time.Second}
	log.Fatal(srv.ListenAndServe())
}
