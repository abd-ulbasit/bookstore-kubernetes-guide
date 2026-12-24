//go:build !owncount

package repair

import (
	"context"

	corev1 "k8s.io/api/core/v1"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

// othersOut counts the pool's other nodes that ARE out, from the Nodes
// themselves, read from the API server.
func (r *Reconciler) othersOut(_ context.Context, rep *v1.NodeRepair, pool []corev1.Node) (int, error) {
	n := 0
	for i := range pool {
		if pool[i].Name != rep.Spec.NodeName && out(&pool[i]) {
			n++
		}
	}
	return n, nil
}
