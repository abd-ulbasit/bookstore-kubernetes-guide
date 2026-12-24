package repair

import (
	"context"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	corev1 "k8s.io/api/core/v1"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

var (
	repairsDesc = prometheus.NewDesc("noderepair_repairs", "NodeRepair objects.", []string{"pool", "phase", "reason"}, nil)
	sizeDesc    = prometheus.NewDesc("noderepair_pool_nodes", "Nodes in the pool.", []string{"pool"}, nil)
	outDesc     = prometheus.NewDesc("noderepair_pool_nodes_out", "Nodes out of service, whoever took them out.", []string{"pool"}, nil)
	limitDesc   = prometheus.NewDesc("noderepair_pool_nodes_out_limit", "Most nodes this controller lets be out.", []string{"pool"}, nil)
	breakerDesc = prometheus.NewDesc("noderepair_breaker_open", "1 while the breaker would refuse a repair.", []string{"pool"}, nil)
)

// Describe and Collect compute the gauges at scrape time from the cache, so they
// are right after a restart. A stale value here delays an alert by seconds.
func (r *Reconciler) Describe(ch chan<- *prometheus.Desc) { prometheus.DescribeByCollect(r, ch) }

func (r *Reconciler) Collect(ch chan<- prometheus.Metric) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var nodes corev1.NodeList
	var reps v1.NodeRepairList
	if r.List(ctx, &nodes) != nil || r.List(ctx, &reps) != nil {
		return
	}
	gauge := func(d *prometheus.Desc, v int, labels ...string) {
		ch <- prometheus.MustNewConstMetric(d, prometheus.GaugeValue, float64(v), labels...)
	}
	pools := map[string][]corev1.Node{}
	for _, n := range nodes.Items {
		if p := n.Labels[PoolLabel]; p != "" {
			pools[p] = append(pools[p], n)
		}
	}
	for pool, members := range pools {
		down := 0
		for i := range members {
			if out(&members[i]) {
				down++
			}
		}
		gauge(sizeDesc, len(members), pool)
		gauge(outDesc, down, pool)
		if max, err := r.maxOut(len(members)); err == nil {
			gauge(limitDesc, max, pool)
		}
		open := 0
		if _, o := r.breaker(members); o {
			open = 1
		}
		gauge(breakerDesc, open, pool)
	}
	count := map[[3]string]int{}
	for _, rep := range reps.Items {
		count[[3]string{rep.Spec.Pool, string(rep.Status.Phase), rep.Status.Reason}]++
	}
	for k, n := range count {
		gauge(repairsDesc, n, k[0], k[1], k[2])
	}
}
