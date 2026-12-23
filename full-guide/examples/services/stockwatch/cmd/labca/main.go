// Command labca writes the throwaway certificates of the lab into a directory.
package main

import (
	"flag"
	"log"
	"os"
	"time"

	"github.com/bookstore/services/stockwatch/internal/pki"
)

func main() {
	short := flag.Duration("short", 20*time.Second, "lifetime of the certificate named shortlived")
	flag.Parse()
	if flag.NArg() != 1 {
		log.Fatal("usage: labca [-short 20s] DIR")
	}
	dir := flag.Arg(0)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		log.Fatal(err)
	}
	if err := pki.Lab(dir, *short); err != nil {
		log.Fatal(err)
	}
}
