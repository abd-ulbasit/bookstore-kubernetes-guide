package release

import (
	"context"
	"errors"

	v1 "bookstore.example/model-release/api/v1alpha1"
)

// JobState is as much of a Job as the controller cares about.
type JobState int

const (
	JobRunning JobState = iota
	JobSucceeded
	JobFailed
	// JobMismatch is a verify Job that read the file and found another digest.
	JobMismatch
)

// ErrTaken means somebody else now owns the route's weights.
var ErrTaken = errors.New("the route was changed by someone else")

// Cluster is everything the controller reads and writes. The state machine
// knows nothing else, so a test can run it against a map and stop it after any
// single write. Every write must be safe to repeat.
type Cluster interface {
	Releases(ctx context.Context) ([]v1.ModelRelease, error)
	SaveStatus(ctx context.Context, r *v1.ModelRelease) error

	// Job creates the verify or evaluate Job of a release if it is missing and
	// says how it is doing. An empty name asks the API server to generate one.
	Job(ctx context.Context, r *v1.ModelRelease, kind, name string) (string, JobState, string, error)
	Shards(ctx context.Context, job string) ([]string, error)
	DeleteJob(ctx context.Context, job string) error
	// Record keeps a release's results. They are written once and never changed.
	// They belong to the object, not to its name.
	Record(ctx context.Context, r *v1.ModelRelease, results string) error
	Recorded(ctx context.Context, r *v1.ModelRelease) (string, bool, error)

	// A slot is one of two fixed Deployments, blue and green.
	Deploy(ctx context.Context, slot string, r *v1.ModelRelease) error
	Ready(ctx context.Context, slot string) (bool, error)
	Stop(ctx context.Context, slot string) error
	// Runs names the release whose copy the slot holds, or "" for none.
	Runs(ctx context.Context, slot string) (string, error)
	// Weights gives slot this percent of the route and the other slot the rest.
	Weights(ctx context.Context, route, slot string, percent int) error
	Counters(ctx context.Context, route, slot string, limitMs int) (v1.Counters, error)
}

const (
	Blue  = "blue"
	Green = "green"
)

// key names what belongs to one release object. A release that is deleted and
// made again under the same name has another UID, and so inherits nothing.
func key(r *v1.ModelRelease) string {
	uid := string(r.UID)
	return uid[:min(8, len(uid))]
}

func other(slot string) string {
	if slot == Blue {
		return Green
	}
	return Blue
}
