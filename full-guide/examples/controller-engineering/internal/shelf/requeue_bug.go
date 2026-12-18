//go:build bug

package shelf

import ctrl "sigs.k8s.io/controller-runtime"

// PLANTED BUG for the lab (build tag "bug"): the Shelf is marked not ready and
// Reconcile returns with no requeue. Nothing watches Secrets, so when the
// Secret appears nobody calls Reconcile again.
func secretMissing() ctrl.Result { return ctrl.Result{} }
