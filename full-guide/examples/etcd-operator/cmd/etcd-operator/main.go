// The etcd operator: one manager, one controller, a cache limited to one
// namespace. Leader election and the metrics endpoint are left out on purpose;
// 11.14 shows both, and one replica keeps this lab about the membership steps.
package main

import (
	"flag"
	"os"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	"bookstore.example/etcd-operator/internal/etcdop"
)

func main() {
	var (
		namespace = flag.String("namespace", "", "the one namespace to watch and write")
		pkiDir    = flag.String("pki-dir", "/etc/etcd-operator/pki", "directory with ca.crt, tls.crt and tls.key, the operator's client certificate")
		settle    = flag.Duration("settle", 10*time.Second, "how long the cluster must stay quiet between upgrade steps")
	)
	flag.Parse()
	ctrl.SetLogger(zap.New())
	log := ctrl.Log.WithName("setup")
	if *namespace == "" {
		log.Info("-namespace is required")
		os.Exit(2)
	}

	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = etcdop.AddToScheme(scheme)

	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), ctrl.Options{
		Scheme:  scheme,
		Metrics: metricsserver.Options{BindAddress: "0"},
		Cache:   cache.Options{DefaultNamespaces: map[string]cache.Config{*namespace: {}}},
	})
	if err != nil {
		log.Error(err, "manager")
		os.Exit(1)
	}
	r := &etcdop.Reconciler{
		Client: mgr.GetClient(), APIReader: mgr.GetAPIReader(), Settle: *settle,
		NewEtcd: func(c *etcdop.EtcdCluster, names []string) (etcdop.Etcd, error) {
			return etcdop.NewRealEtcd(etcdop.Naming{Cluster: c.Name, Namespace: c.Namespace}, *pkiDir, names)
		},
	}
	if err := r.SetupWithManager(mgr); err != nil {
		log.Error(err, "controller")
		os.Exit(1)
	}
	log.Info("starting", "namespace", *namespace, "settle", settle.String())
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		log.Error(err, "manager exited")
		os.Exit(1)
	}
}
