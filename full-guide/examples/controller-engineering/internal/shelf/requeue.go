//go:build !bug

package shelf

import (
	"time"

	ctrl "sigs.k8s.io/controller-runtime"
)

// secretMissing is what Reconcile returns when the Secret a Shelf names does
// not exist yet. Nothing watches Secrets, so the controller asks to be called
// again on its own.
func secretMissing() ctrl.Result { return ctrl.Result{RequeueAfter: 5 * time.Second} }
