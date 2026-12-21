// hist drives a small workload against etcd and prints every operation as one
// JSON line: who, what, the value, when it started, when it ended and what
// came back. The line format is what cmd/checker reads. Times are wall-clock
// nanoseconds; every client runs in this one process, so they share a clock.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"flag"
	"fmt"
	"math/rand"
	"os"
	"strings"
	"sync"
	"time"

	clientv3 "go.etcd.io/etcd/client/v3"
	"go.uber.org/zap"
)

// Op is one line of the history. Kind is put, get or cas. For a get, Out is
// the value read ("" means the key was absent). For a cas, Ok says whether the
// swap happened. Err is set when the call failed or timed out, which for a
// write means nobody knows whether it took effect. Mode is l for a
// linearizable read and s for a serializable one.
type Op struct {
	Client int    `json:"client"`
	Group  string `json:"group"`
	Kind   string `json:"kind"`
	Key    string `json:"key"`
	Arg    string `json:"arg,omitempty"`
	Old    string `json:"old,omitempty"`
	Out    string `json:"out,omitempty"`
	Ok     bool   `json:"ok,omitempty"`
	Err    string `json:"err,omitempty"`
	Mode   string `json:"mode,omitempty"`
	Call   int64  `json:"call"`
	Return int64  `json:"return"`
}

func main() {
	writeEPs := flag.String("write-endpoints", "", "comma-separated endpoints for the writer clients")
	readEPs := flag.String("read-endpoints", "", "comma-separated endpoints for the reader clients (optional)")
	writers := flag.Int("writers", 3, "clients that put, cas and get")
	readers := flag.Int("readers", 0, "clients that only get, from the read endpoints")
	readMode := flag.String("read-consistency", "l", "reader consistency, l (linearizable) or s (serializable); a list such as l,s gives each reader the next one")
	dur := flag.Duration("d", 8*time.Second, "how long the workload runs")
	opTimeout := flag.Duration("op-timeout", 2*time.Second, "per-operation timeout")
	prefix := flag.String("prefix", "/p11-16/hist/", "key prefix")
	nkeys := flag.Int("keys", 3, "number of keys")
	seed := flag.Bool("seed", false, "write an initial value to every key first, as recorded puts")
	flag.Parse()

	cfg, err := tlsConfig("/pki/ca.crt", "/pki/tls.crt", "/pki/tls.key")
	if err != nil {
		fmt.Fprintln(os.Stderr, "tls:", err)
		os.Exit(2)
	}
	var mu sync.Mutex
	enc := json.NewEncoder(os.Stdout)
	emit := func(o Op) { mu.Lock(); enc.Encode(o); mu.Unlock() }

	keys := make([]string, *nkeys)
	for i := range keys {
		keys[i] = fmt.Sprintf("%sk%d", *prefix, i)
	}
	ctx, stop := context.WithTimeout(context.Background(), *dur)
	defer stop()
	var wg sync.WaitGroup

	newClient := func(eps string) *clientv3.Client {
		c, err := clientv3.New(clientv3.Config{Endpoints: strings.Split(eps, ","), TLS: cfg, DialTimeout: 5 * time.Second, Logger: zap.NewNop()})
		if err != nil {
			fmt.Fprintln(os.Stderr, "etcd client:", err)
			os.Exit(2)
		}
		return c
	}
	run := func(c *clientv3.Client, o Op) Op {
		cctx, cancel := context.WithTimeout(context.Background(), *opTimeout)
		defer cancel()
		var err error
		o.Call = time.Now().UnixNano()
		switch o.Kind {
		case "put":
			_, err = c.Put(cctx, o.Key, o.Arg)
			o.Ok = err == nil
		case "cas":
			var cmp clientv3.Cmp
			if o.Old == "" {
				cmp = clientv3.Compare(clientv3.CreateRevision(o.Key), "=", 0)
			} else {
				cmp = clientv3.Compare(clientv3.Value(o.Key), "=", o.Old)
			}
			var r *clientv3.TxnResponse
			r, err = c.Txn(cctx).If(cmp).Then(clientv3.OpPut(o.Key, o.Arg)).Commit()
			o.Ok = err == nil && r.Succeeded
		case "get":
			opts := []clientv3.OpOption{}
			if o.Mode == "s" {
				opts = append(opts, clientv3.WithSerializable())
			}
			var r *clientv3.GetResponse
			r, err = c.Get(cctx, o.Key, opts...)
			if err == nil && len(r.Kvs) > 0 {
				o.Out = string(r.Kvs[0].Value)
			}
		}
		o.Return = time.Now().UnixNano()
		if err != nil {
			o.Err = err.Error()
		}
		return o
	}

	if *seed {
		c := newClient(*writeEPs)
		for i, k := range keys {
			emit(run(c, Op{Client: 0, Group: "seed", Kind: "put", Key: k, Arg: fmt.Sprintf("init-%d", i)}))
		}
		c.Close()
	}
	for w := 1; w <= *writers; w++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			c := newClient(*writeEPs)
			defer c.Close()
			rng := rand.New(rand.NewSource(int64(id)))
			last := map[string]string{}
			for n := 0; ctx.Err() == nil; n++ {
				k := keys[rng.Intn(len(keys))]
				o := Op{Client: id, Group: "writer", Key: k, Mode: "l"}
				switch r := rng.Intn(10); {
				case r < 4:
					o.Kind, o.Arg = "put", fmt.Sprintf("w%d-%d", id, n)
				case r < 6:
					o.Kind, o.Arg, o.Old = "cas", fmt.Sprintf("w%d-%d", id, n), last[k]
				default:
					o.Kind = "get"
				}
				o = run(c, o)
				switch {
				case o.Kind == "get" && o.Err == "":
					last[k] = o.Out
				case o.Kind == "put" && o.Err == "", o.Kind == "cas" && o.Ok:
					last[k] = o.Arg
				}
				emit(o)
				time.Sleep(time.Duration(30+rng.Intn(40)) * time.Millisecond)
			}
		}(w)
	}
	for r := 0; r < *readers; r++ {
		wg.Add(1)
		modes := strings.Split(*readMode, ",")
		go func(id int, mode string) {
			defer wg.Done()
			c := newClient(*readEPs)
			defer c.Close()
			rng := rand.New(rand.NewSource(int64(id)))
			for ctx.Err() == nil {
				emit(run(c, Op{Client: id, Group: "reader-" + mode, Kind: "get", Key: keys[rng.Intn(len(keys))], Mode: mode}))
				time.Sleep(100 * time.Millisecond)
			}
		}(100+r, modes[r%len(modes)])
	}
	wg.Wait()
}

func tlsConfig(ca, crt, key string) (*tls.Config, error) {
	pair, err := tls.LoadX509KeyPair(crt, key)
	if err != nil {
		return nil, err
	}
	pem, err := os.ReadFile(ca)
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(pem)
	return &tls.Config{Certificates: []tls.Certificate{pair}, RootCAs: pool, MinVersion: tls.VersionTLS12}, nil
}
