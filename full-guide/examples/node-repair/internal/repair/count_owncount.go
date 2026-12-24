//go:build owncount

// DELIBERATELY WRONG, built only with -tags owncount for the lab. It counts the
// controller's own repairs, from the cache. It cannot see a node that a person
// cordoned, and the cache can be behind the write made a moment ago.
package repair

import (
	"context"

	corev1 "k8s.io/api/core/v1"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

func (r *Reconciler) othersOut(ctx context.Context, rep *v1.NodeRepair, _ []corev1.Node) (int, error) {
	var all v1.NodeRepairList
	if err := r.List(ctx, &all); err != nil {
		return 0, err
	}
	n := 0
	for _, o := range all.Items {
		switch o.Status.Phase {
		case "", v1.Suspected, v1.Returned:
		default:
			if o.Spec.Pool == rep.Spec.Pool && o.Name != rep.Name {
				n++
			}
		}
	}
	return n, nil
}
