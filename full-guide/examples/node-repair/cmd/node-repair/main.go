// Command node-repair runs the controller.
package main

import (
	"flag"
	"os"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/util/intstr"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	"sigs.k8s.io/controller-runtime/pkg/metrics"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	v1 "bookstore.example/node-repair/api/v1alpha1"
	"bookstore.example/node-repair/internal/repair"
)

func main() {
	var cfg repair.Config
	condition := flag.String("condition", "GPUFatalXid", "node condition that means bad (chapter 12.12 sets this one)")
	maxOut := flag.String("max-out", "1", "nodes of a pool out at once: a number or a percentage")
	service := flag.String("repair-url", "http://fakerepair:8080", "the repair service")
	namespace := flag.String("namespace", "p11-19-system", "namespace of the acceptance Jobs and the leader Lease")
	flag.IntVar(&cfg.BreakerPercent, "breaker-percent", 30, "stop when more than this share of a pool turns bad; 0 is off")
	flag.DurationVar(&cfg.Hold, "hold", 2*time.Minute, "how long the condition must stay True")
	flag.DurationVar(&cfg.Window, "window", 10*time.Minute, "the breaker's window")
	flag.DurationVar(&cfg.DrainTimeout, "drain-timeout", 10*time.Minute, "then NeedsPerson")
	flag.DurationVar(&cfg.RepairTimeout, "repair-timeout", time.Hour, "then NeedsPerson")
	flag.DurationVar(&cfg.TestTimeout, "test-timeout", 15*time.Minute, "then NeedsPerson")
	flag.DurationVar(&cfg.Poll, "poll", 5*time.Second, "wait between checks of an open repair")
	flag.Parse()
	ctrl.SetLogger(zap.New())
	log := ctrl.Log.WithName("setup")
	cfg.Condition, cfg.MaxOut, cfg.Namespace = corev1.NodeConditionType(*condition), intstr.Parse(*maxOut), *namespace
	if _, err := intstr.GetScaledValueFromIntOrPercent(&cfg.MaxOut, 100, false); err != nil {
		log.Error(err, "bad flags: --max-out is N or P%")
		os.Exit(2)
	}
	if err := cfg.Check(); err != nil {
		log.Error(err, "bad flags")
		os.Exit(2)
	}

	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = v1.AddToScheme(scheme)
	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), ctrl.Options{
		Scheme:                 scheme,
		Client:                 client.Options{Cache: &client.CacheOptions{DisableFor: repair.Uncached()}},
		LeaderElection:         true,
		LeaderElectionID:       "node-repair",
		HealthProbeBindAddress: ":8081",
		// Loopback only: reading it takes the right to port-forward to the Pod.
		Metrics:                       metricsserver.Options{BindAddress: "127.0.0.1:8080"},
		LeaderElectionNamespace:       *namespace,
		LeaderElectionReleaseOnCancel: true,
	})
	if err != nil {
		log.Error(err, "manager")
		os.Exit(1)
	}
	r := &repair.Reconciler{Client: mgr.GetClient(), Live: mgr.GetAPIReader(),
		Service: repair.HTTP{BaseURL: *service}, Cfg: cfg, Now: time.Now}
	metrics.Registry.MustRegister(r)
	if err := r.SetupWithManager(mgr); err != nil {
		log.Error(err, "controller")
		os.Exit(1)
	}
	_ = mgr.AddHealthzCheck("healthz", healthz.Ping)
	_ = mgr.AddReadyzCheck("readyz", healthz.Ping)
	log.Info("starting", "condition", cfg.Condition, "hold", cfg.Hold, "maxOut", cfg.MaxOut.String(), "breakerPercent", cfg.BreakerPercent)
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		log.Error(err, "manager exited")
		os.Exit(1)
	}
}
