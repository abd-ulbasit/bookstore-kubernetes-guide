//go:build !v1

package shelf

import (
	"context"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const Version = "v2"

// inputs reads the ISBN from the Secret the Shelf names, but only when that
// Secret carries the opt-in label. The author of a Shelf chooses the name, so
// without the label the controller would hand any Secret's isbn key to anyone
// who can create a Shelf and read ConfigMaps. A Secret that has not opted in
// is refused before its data is looked at.
func (r *Reconciler) inputs(ctx context.Context, s *Shelf) (isbn string, st inputState, err error) {
	var sec corev1.Secret
	err = r.Get(ctx, client.ObjectKey{Namespace: s.Namespace, Name: s.Spec.IsbnSecret}, &sec)
	if apierrors.IsNotFound(err) {
		return "", inputsMissing, nil
	}
	if err != nil {
		return "", inputsOK, err
	}
	if sec.Labels[InputLabel] != "true" {
		return "", inputsRefused, nil
	}
	return string(sec.Data["isbn"]), inputsOK, nil
}

func render(s *Shelf, isbn string) map[string]string {
	return map[string]string{"title": s.Spec.Title, "isbn": isbn, "controller": Version}
}
