//go:build !v1

package shelf

import (
	"context"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const Version = "v2"

// inputs reads the ISBN from the Secret the Shelf names. found is false while
// the Secret does not exist.
func (r *Reconciler) inputs(ctx context.Context, s *Shelf) (isbn string, found bool, err error) {
	var sec corev1.Secret
	err = r.Get(ctx, client.ObjectKey{Namespace: s.Namespace, Name: s.Spec.IsbnSecret}, &sec)
	if apierrors.IsNotFound(err) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return string(sec.Data["isbn"]), true, nil
}

func render(s *Shelf, isbn string) map[string]string {
	return map[string]string{"title": s.Spec.Title, "isbn": isbn, "controller": Version}
}
