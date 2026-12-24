//go:build genname

package release

import (
	"context"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

// ensureJob, broken on purpose: the Job gets a generated name, which only the
// status remembers. Kill the controller between the two writes and the next one
// knows of no Job and starts another.
func (c *Controller) ensureJob(ctx context.Context, r *v1.ModelRelease, kind string) (JobState, string, error) {
	name, state, message, err := c.Cluster.Job(ctx, r, kind, r.Status.Job)
	if err == nil && r.Status.Job == "" {
		r.Status.Job = name
		err = c.Cluster.SaveStatus(ctx, r)
	}
	return state, message, err
}
