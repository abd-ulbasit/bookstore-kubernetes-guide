package release

import (
	"github.com/prometheus/client_golang/prometheus"
	"sigs.k8s.io/controller-runtime/pkg/metrics"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

var (
	info = prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "modelrelease_info",
		Help: "1 for each release, labelled with where it is."}, []string{"release", "phase", "reason"})
	since = prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "modelrelease_phase_start_seconds",
		Help: "When the release entered its phase."}, []string{"release", "phase"})
	weight = prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "modelrelease_candidate_weight",
		Help: "Percent of the route the controller wants the candidate to have."}, []string{"release"})
)

func init() { metrics.Registry.MustRegister(info, since, weight) }

// Observe sets the gauges from the objects themselves, so a restarted
// controller reports the same as the one before it.
func Observe(all []v1.ModelRelease) {
	info.Reset()
	since.Reset()
	weight.Reset()
	for _, r := range all {
		phase := string(r.Status.Phase)
		info.WithLabelValues(r.Name, phase, r.Status.Reason).Set(1)
		if r.Status.Since != nil {
			since.WithLabelValues(r.Name, phase).Set(float64(r.Status.Since.Unix()))
		}
		weight.WithLabelValues(r.Name).Set(float64(r.Status.Weight))
	}
}
