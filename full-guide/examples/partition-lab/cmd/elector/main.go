// elector is two copies of a small leader-elected worker. The copy holding the
// Lease writes a shared document in etcd every few seconds. Between checking
// that it still leads and writing, it spends -prepare seconds on "work": a
// stand-in for a garbage-collection pause, a slow disk or a throttled CPU.
// Stop the process in that gap for longer than the lease and the check is stale
// by the time the write goes out.
//
// With -fencing, a leader first claims the store with a token, the Lease's
// leaseTransitions counter, which rises each time the holder changes. Every
// write is one etcd transaction that succeeds only while the store still holds
// that token, so a holder that was replaced is refused.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"log"
	"os"
	"strings"
	"sync/atomic"
	"time"

	clientv3 "go.etcd.io/etcd/client/v3"
	"go.uber.org/zap"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/leaderelection"
	"k8s.io/client-go/tools/leaderelection/resourcelock"
)

const (
	docKey   = "/p11-16/doc"
	fenceKey = "/p11-16/fence"
	logKey   = "/p11-16/log/"
)

func main() {
	ns := flag.String("namespace", "", "namespace of the Lease")
	name := flag.String("lease", "p11-16-elector", "name of the Lease")
	eps := flag.String("endpoints", "", "etcd endpoints")
	fencing := flag.Bool("fencing", false, "claim the store with a token and write only while it holds")
	lease := flag.Duration("lease-duration", 10*time.Second, "leaseDuration")
	renew := flag.Duration("renew-deadline", 7*time.Second, "renewDeadline")
	retry := flag.Duration("retry-period", 2*time.Second, "retryPeriod")
	prepare := flag.Duration("prepare", 6*time.Second, "work between the leadership check and the write")
	flag.Parse()
	id := os.Getenv("POD_NAME")
	log.SetFlags(log.Ltime | log.Lmicroseconds | log.Lmsgprefix)
	log.SetPrefix(id + " ")

	cfg, err := rest.InClusterConfig()
	must(err)
	kc := kubernetes.NewForConfigOrDie(cfg)
	pair, err := tls.LoadX509KeyPair("/pki/tls.crt", "/pki/tls.key")
	must(err)
	pem, err := os.ReadFile("/pki/ca.crt")
	must(err)
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(pem)
	ec, err := clientv3.New(clientv3.Config{Endpoints: strings.Split(*eps, ","), DialTimeout: 5 * time.Second, Logger: zap.NewNop(),
		TLS: &tls.Config{Certificates: []tls.Certificate{pair}, RootCAs: pool, MinVersion: tls.VersionTLS12}})
	must(err)

	var leading atomic.Bool
	lock := &resourcelock.LeaseLock{
		LeaseMeta:  metav1.ObjectMeta{Name: *name, Namespace: *ns},
		Client:     kc.CoordinationV1(),
		LockConfig: resourcelock.ResourceLockConfig{Identity: id},
	}
	for {
		leaderelection.RunOrDie(context.Background(), leaderelection.LeaderElectionConfig{
			Lock: lock, LeaseDuration: *lease, RenewDeadline: *renew, RetryPeriod: *retry,
			Callbacks: leaderelection.LeaderCallbacks{
				OnStartedLeading: func(ctx context.Context) {
					l, err := kc.CoordinationV1().Leases(*ns).Get(ctx, *name, metav1.GetOptions{})
					must(err)
					token := int32(0)
					if l.Spec.LeaseTransitions != nil {
						token = *l.Spec.LeaseTransitions
					}
					log.Printf("started leading, lease transitions = %d", token)
					leading.Store(true)
					work(ctx, ec, id, token, *fencing, *prepare, &leading)
				},
				OnStoppedLeading: func() {
					leading.Store(false)
					log.Printf("stopped leading")
				},
			},
		})
	}
}

// work is the leader's loop: check, prepare, write.
func work(ctx context.Context, ec *clientv3.Client, id string, token int32, fencing bool, prepare time.Duration, leading *atomic.Bool) {
	fence := fmt.Sprintf("%010d", token)
	if fencing {
		// The first claim creates the key; later ones must beat the stored token.
		r, err := ec.Txn(ctx).If(clientv3.Compare(clientv3.CreateRevision(fenceKey), "=", 0)).
			Then(clientv3.OpPut(fenceKey, fence)).Commit()
		if err == nil && !r.Succeeded {
			r, err = ec.Txn(ctx).If(clientv3.Compare(clientv3.Value(fenceKey), "<", fence)).
				Then(clientv3.OpPut(fenceKey, fence)).Commit()
		}
		if err != nil || !r.Succeeded {
			log.Printf("could not claim the store with token %s (%v); not writing", fence, err)
			return
		}
		log.Printf("claimed the store with token %s", fence)
	}
	for n := 1; leading.Load() && ctx.Err() == nil; n++ {
		log.Printf("write %d: still the leader, preparing for %s", n, prepare)
		time.Sleep(prepare)
		val := fmt.Sprintf("holder=%s token=%d write=%d", id, token, n)
		ops := []clientv3.Op{clientv3.OpPut(docKey, val), clientv3.OpPut(fmt.Sprintf("%s%s-%03d", logKey, id, n), val)}
		var err error
		if !fencing {
			if _, err = ec.Txn(ctx).Then(ops...).Commit(); err != nil {
				log.Printf("write %d: error %v", n, err)
			} else {
				log.Printf("write %d: stored %q", n, val)
			}
			continue
		}
		r, err := ec.Txn(ctx).If(clientv3.Compare(clientv3.Value(fenceKey), "=", fence)).Then(ops...).
			Else(clientv3.OpGet(fenceKey)).Commit()
		switch {
		case err != nil:
			log.Printf("write %d: error %v", n, err)
		case r.Succeeded:
			log.Printf("write %d: stored %q", n, val)
		default:
			held := "?"
			if kvs := r.Responses[0].GetResponseRange().Kvs; len(kvs) > 0 {
				held = string(kvs[0].Value)
			}
			log.Printf("write %d: REFUSED, the store holds fence %s and this holder's token is %s", n, held, fence)
		}
	}
}

func must(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
