//go:build v1

package shelf

import "context"

// The old controller (build tag "v1"): it predates the ISBN and never reads the
// Secret. The upgrade test runs it first, then replaces it with the default build.
const Version = "v1"

func (r *Reconciler) inputs(_ context.Context, _ *Shelf) (string, inputState, error) {
	return "", inputsOK, nil
}

func render(s *Shelf, _ string) map[string]string {
	return map[string]string{"title": s.Spec.Title, "controller": Version}
}
