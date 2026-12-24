// Command model-release runs the controller.
package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	v1 "bookstore.example/model-release/api/v1alpha1"
	"bookstore.example/model-release/internal/release"
)

func main() {
	k := &release.Kube{}
	flag.StringVar(&k.Namespace, "namespace", "p12-27-serve", "namespace of the releases, the route and the slots")
	flag.StringVar(&k.EvalNS, "eval-namespace", "p12-27-eval", "namespace of the evaluation Jobs and results")
	flag.StringVar(&k.Gateway, "gateway", "llm", "Gateway the route attaches to")
	flag.StringVar(&k.Scorer, "scorer-image", "p12-27/model-release:v1", "image that holds /scorer")
	flag.StringVar(&k.StatsURL, "stats-url", "http://proxy-stats.envoy-gateway-system.svc:19001/stats/prometheus", "gateway proxy metrics")
	printRoute := flag.String("print-route", "", "print the first HTTPRoute of this name and exit")
	flag.Parse()
	if *printRoute != "" {
		b, err := k.Route(*printRoute)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		fmt.Println(string(b))
		return
	}
	ctrl.SetLogger(zap.New())
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))
	if err := run(k); err != nil {
		fmt.Fprintln(os.Stderr, "model-release:", err)
		os.Exit(1)
	}
}

func run(k *release.Kube) error {
	s := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(s); err != nil {
		return err
	}
	if err := v1.AddToScheme(s); err != nil {
		return err
	}
	cfg, err := ctrl.GetConfig()
	if err != nil {
		return err
	}
	// The cache only wakes the controller. It watches one kind in one
	// namespace, which is also all the RBAC allows.
	mgr, err := ctrl.NewManager(cfg, ctrl.Options{Scheme: s,
		Cache:   cache.Options{DefaultNamespaces: map[string]cache.Config{k.Namespace: {}}},
		Metrics: metricsserver.Options{BindAddress: ":8080"}})
	if err != nil {
		return err
	}
	if k.Client, err = client.New(cfg, client.Options{Scheme: s}); err != nil {
		return err
	}
	c := &release.Controller{Cluster: k, Now: time.Now}
	// One worker: two releases must never decide at the same moment that the
	// route is free.
	err = ctrl.NewControllerManagedBy(mgr).For(&v1.ModelRelease{}).
		WithOptions(controller.Options{MaxConcurrentReconciles: 1}).
		Complete(reconcile.Func(func(ctx context.Context, req reconcile.Request) (reconcile.Result, error) {
			done, err := c.Reconcile(ctx, req.Name)
			if done {
				// A change to the object still wakes the controller.
				return reconcile.Result{}, err
			}
			return reconcile.Result{RequeueAfter: 2 * time.Second}, err
		}))
	if err != nil {
		return err
	}
	return mgr.Start(ctrl.SetupSignalHandler())
}
