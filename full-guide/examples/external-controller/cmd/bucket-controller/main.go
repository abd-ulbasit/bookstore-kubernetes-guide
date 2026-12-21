// The CloudBucket controller: one manager, one controller, a namespace-scoped
// cache. Leader election and metrics are off here (one replica; 11.14 covers
// both), so that the lab shows only what is new in this chapter.
package main

import (
	"flag"
	"fmt"
	"os"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/utils/ptr"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	"bookstore.example/external-controller/internal/bucket"
	"bookstore.example/external-controller/internal/cloud"
)

func main() {
	var (
		namespace   = flag.String("watch-namespace", "", "watch only this namespace (empty: all)")
		apiURL      = flag.String("api-url", "http://fakecloud.p11-17-cloud.svc:8080", "the cloud API")
		tokenFile   = flag.String("token-file", "/var/run/cloud/token", "the API token, read on every call")
		poll        = flag.Duration("poll", time.Second, "wait between checks while something is in flight")
		resync      = flag.Duration("resync", 15*time.Second, "wait between checks of a settled bucket (drift)")
		propagation = flag.Duration("propagation", 90*time.Second, "how long a new bucket may stay unreadable")
		idempotent  = flag.Bool("idempotency", true, "send an Idempotency-Key on create")
		backoff     = flag.Bool("backoff", true, "on 429 let the work queue's rate limiter space the retries")
		naive       = flag.Duration("naive-retry", 100*time.Millisecond, "with -backoff=false: retry after this")
		base        = flag.Duration("backoff-base", 500*time.Millisecond, "first retry wait")
		maxWait     = flag.Duration("backoff-max", 30*time.Second, "longest retry wait")
		workers     = flag.Int("workers", 4, "reconcile workers")
		crashOnce   = flag.String("crash-once-after-create", "", "lab hook: exit once, right after a create is accepted, using this file as the marker")
	)
	flag.Parse()
	ctrl.SetLogger(zap.New())
	log := ctrl.Log.WithName("setup")

	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = bucket.AddToScheme(scheme)
	opts := ctrl.Options{
		Scheme:                 scheme,
		Metrics:                metricsserver.Options{BindAddress: "0"},
		HealthProbeBindAddress: ":8081",
		Client: client.Options{Cache: &client.CacheOptions{
			EnableReadYourWritesConsistency: ptr.To(true),
		}},
	}
	if *namespace != "" {
		opts.Cache = cache.Options{DefaultNamespaces: map[string]cache.Config{*namespace: {}}}
	}
	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), opts)
	if err != nil {
		log.Error(err, "manager")
		os.Exit(1)
	}
	r := &bucket.Reconciler{Client: mgr.GetClient(), Cloud: &cloud.Client{BaseURL: *apiURL, TokenFile: *tokenFile},
		Poll: *poll, Resync: *resync, Propagation: *propagation, Idempotent: *idempotent, Backoff: *backoff,
		NaiveRetry: *naive, Workers: *workers, BackoffBase: *base, BackoffMax: *maxWait}
	if *crashOnce != "" {
		r.AfterCreate = func() error {
			if _, err := os.Stat(*crashOnce); err == nil {
				return nil
			}
			_ = os.WriteFile(*crashOnce, []byte("x"), 0o600)
			fmt.Println("crash hook: the create was accepted and the status is not written; exiting")
			os.Exit(137)
			return nil
		}
	}
	if err := r.SetupWithManager(mgr); err != nil {
		log.Error(err, "controller")
		os.Exit(1)
	}
	_ = mgr.AddHealthzCheck("healthz", healthz.Ping)
	_ = mgr.AddReadyzCheck("readyz", healthz.Ping)
	log.Info("starting", "idempotency", *idempotent, "backoff", *backoff, "resync", *resync)
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		log.Error(err, "manager exited")
		os.Exit(1)
	}
}
