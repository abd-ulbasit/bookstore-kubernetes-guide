// The Shelf controller: one manager, one controller, leader election, a
// namespace-scoped cache and the secure metrics endpoint.
package main

import (
	"flag"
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
	"sigs.k8s.io/controller-runtime/pkg/metrics/filters"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	"bookstore.example/controller-engineering/internal/shelf"
)

func main() {
	var (
		namespace    = flag.String("watch-namespace", "", "watch only this namespace (empty: all)")
		metricsAddr  = flag.String("metrics-bind-address", ":8443", "metrics address, served over TLS with authn and authz")
		leaderElect  = flag.Bool("leader-elect", true, "use a Lease so only one replica reconciles")
		leaseTTL     = flag.Duration("lease-duration", 15*time.Second, "how long a lease holds without a renewal")
		renewBy      = flag.Duration("renew-deadline", 10*time.Second, "how long the leader keeps retrying a renewal")
		retryEvery   = flag.Duration("retry-period", 2*time.Second, "how often a candidate tries the lease")
		release      = flag.Bool("release-on-cancel", true, "give the lease up on a clean shutdown")
		workers      = flag.Int("max-concurrent-reconciles", 1, "reconcile workers")
		qps          = flag.Float64("kube-api-qps", 0, "client-side QPS; 0 keeps controller-runtime's default (no client-side limit)")
		burst        = flag.Int("kube-api-burst", 0, "client-side burst, used with -kube-api-qps")
		readOwnWrite = flag.Bool("read-your-writes", true, "block cached reads until the cache has seen this process's writes")
	)
	flag.Parse()
	ctrl.SetLogger(zap.New())
	log := ctrl.Log.WithName("setup")

	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = shelf.AddToScheme(scheme)

	cfg := ctrl.GetConfigOrDie()
	if *qps > 0 {
		cfg.QPS, cfg.Burst = float32(*qps), *burst
	}
	opts := ctrl.Options{
		Scheme: scheme,
		Metrics: metricsserver.Options{
			BindAddress:    *metricsAddr,
			SecureServing:  true,
			FilterProvider: filters.WithAuthenticationAndAuthorization,
		},
		HealthProbeBindAddress:        ":8081",
		LeaderElection:                *leaderElect,
		LeaderElectionID:              "shelf-controller.lab.bookstore.example",
		LeaderElectionReleaseOnCancel: *release,
		LeaseDuration:                 leaseTTL,
		RenewDeadline:                 renewBy,
		RetryPeriod:                   retryEvery,
		Client: client.Options{Cache: &client.CacheOptions{
			EnableReadYourWritesConsistency: ptr.To(*readOwnWrite),
		}},
	}
	if *namespace != "" {
		opts.Cache = cache.Options{DefaultNamespaces: map[string]cache.Config{*namespace: {}}}
	}
	mgr, err := ctrl.NewManager(cfg, opts)
	if err != nil {
		log.Error(err, "manager")
		os.Exit(1)
	}
	if err := (&shelf.Reconciler{Client: mgr.GetClient(), APIReader: mgr.GetAPIReader(), Workers: *workers}).SetupWithManager(mgr); err != nil {
		log.Error(err, "controller")
		os.Exit(1)
	}
	_ = mgr.AddHealthzCheck("healthz", healthz.Ping)
	_ = mgr.AddReadyzCheck("readyz", healthz.Ping)
	log.Info("starting", "version", shelf.Version)
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		log.Error(err, "manager exited")
		os.Exit(1)
	}
}
