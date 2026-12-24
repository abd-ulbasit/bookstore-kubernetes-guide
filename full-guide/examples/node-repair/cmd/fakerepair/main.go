// Command fakerepair serves the stand-in repair service.
package main

import (
	"flag"
	"log"
	"net/http"
	"time"

	"bookstore.example/node-repair/internal/fakerepair"
)

func main() {
	delay := flag.Duration("delay", 15*time.Second, "how long a pretend repair takes")
	flag.Parse()
	s := &fakerepair.Server{Delay: *delay, Now: time.Now}
	srv := &http.Server{Addr: ":8080", Handler: s.Handler(), ReadHeaderTimeout: 5 * time.Second}
	log.Fatal(srv.ListenAndServe())
}
