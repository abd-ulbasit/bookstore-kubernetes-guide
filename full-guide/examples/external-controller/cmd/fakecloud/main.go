// fakecloud serves the fake cloud API on one port and its lab control panel on
// loopback only, so no other Pod can reach the panel.
package main

import (
	"flag"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"time"

	"bookstore.example/external-controller/internal/fakecloud"
)

func main() {
	var (
		addr      = flag.String("listen", ":8080", "the API")
		adminAddr = flag.String("admin-listen", "127.0.0.1:8081", "the control panel; keep it on loopback")
		tokenFile = flag.String("token-file", "/var/run/cloud/token", "the bearer token the API accepts")
		opDelay   = flag.Duration("op-delay", 3*time.Second, "how long a create or delete takes")
		readLag   = flag.Duration("read-lag", 2*time.Second, "how long a new bucket stays unreadable")
	)
	flag.Parse()
	tok, err := os.ReadFile(*tokenFile)
	if err != nil || strings.TrimSpace(string(tok)) == "" {
		slog.Error("no token", "file", *tokenFile)
		os.Exit(1)
	}
	log := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{ReplaceAttr: func(_ []string, a slog.Attr) slog.Attr {
		if a.Key == slog.TimeKey {
			a.Value = slog.StringValue(a.Value.Time().UTC().Format("15:04:05.000"))
		}
		return a
	}}))
	s := fakecloud.New(strings.TrimSpace(string(tok)), fakecloud.Config{OpDelay: *opDelay, ReadLag: *readLag}, log)
	go func() {
		if err := (&http.Server{Addr: *adminAddr, Handler: s.Admin(), ReadHeaderTimeout: 5 * time.Second}).ListenAndServe(); err != nil {
			slog.Error("admin", "err", err)
			os.Exit(1)
		}
	}()
	log.Info("fake cloud up", "listen", *addr, "opDelay", *opDelay, "readLag", *readLag)
	srv := &http.Server{Addr: *addr, Handler: s.Handler(), ReadHeaderTimeout: 5 * time.Second}
	if err := srv.ListenAndServe(); err != nil {
		slog.Error("api", "err", err)
		os.Exit(1)
	}
}
