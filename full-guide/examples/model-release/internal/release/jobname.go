//go:build !genname

package release

import (
	"context"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

// ensureJob names the Job after the release and the file's digest. A controller
// that was killed after creating it finds the same Job again, so there is one
// evaluation per release however often it restarts.
func (c *Controller) ensureJob(ctx context.Context, r *v1.ModelRelease, kind string) (JobState, string, error) {
	name, state, message, err := c.Cluster.Job(ctx, r, kind, r.Name+"-"+kind+"-"+r.Spec.Model[:8])
	r.Status.Job = name
	return state, message, err
}
