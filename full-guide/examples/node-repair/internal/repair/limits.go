package repair

import (
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// maxOut turns "2" or "25%" into a number of nodes. A percentage is rounded
// down, so 25% of 3 nodes is none: a safety limit should not round itself up.
func (r *Reconciler) maxOut(poolSize int) (int, error) {
	return intstr.GetScaledValueFromIntOrPercent(&r.Cfg.MaxOut, poolSize, false)
}

// out reports whether a node is out of service, whoever took it out: cordoned
// by a person, held by us, or not Ready.
func out(n *corev1.Node) bool {
	if n.Spec.Unschedulable || tainted(n) {
		return true
	}
	c := condition(n, corev1.NodeReady)
	return c == nil || c.Status != corev1.ConditionTrue
}

// breaker reports how many nodes of the pool turned bad inside the window. When
// that is a large share, the detector is a likelier fault than the hardware, and
// draining would spread its mistake. One node alone never trips it.
func (r *Reconciler) breaker(pool []corev1.Node) (bad int, open bool) {
	for i := range pool {
		c := condition(&pool[i], r.Cfg.Condition)
		if c != nil && c.Status == corev1.ConditionTrue && r.Now().Sub(c.LastTransitionTime.Time) <= r.Cfg.Window {
			bad++
		}
	}
	return bad, r.Cfg.BreakerPercent > 0 && bad > 1 && bad*100 > r.Cfg.BreakerPercent*len(pool)
}
