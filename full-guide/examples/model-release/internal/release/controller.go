// Package release is the model release controller: verify the file, evaluate
// it against what serves now, move traffic in steps, and go back if it goes
// wrong. It does one small write at a time and re-reads the world, so it can be
// killed after any of them.
package release

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	v1 "bookstore.example/model-release/api/v1alpha1"
	"bookstore.example/model-release/internal/gate"
)

type Controller struct {
	Cluster Cluster
	Now     func() time.Time
}

// Reconcile takes one release as far as it can get without waiting.
// The result says whether the release has nothing more to do, so that the
// caller stops coming back to it.
func (c *Controller) Reconcile(ctx context.Context, name string) (done bool, err error) {
	all, err := c.Cluster.Releases(ctx)
	if err != nil {
		return false, err
	}
	Observe(all)
	var r *v1.ModelRelease
	for i := range all {
		if all[i].Name == name {
			r = &all[i]
		}
	}
	if r == nil || r.Status.Phase.Done() {
		return true, nil
	}
	err = c.advance(ctx, r, all)
	return r.Status.Phase.Done(), err
}

func (c *Controller) advance(ctx context.Context, r *v1.ModelRelease, all []v1.ModelRelease) error {
	switch r.Status.Phase {
	case "", v1.Pending:
		return c.pending(ctx, r, all)
	case v1.Verifying:
		return c.verifying(ctx, r)
	case v1.Evaluating:
		return c.evaluating(ctx, r, all)
	case v1.Shifting:
		return c.shifting(ctx, r, all)
	}
	return fmt.Errorf("unknown phase %q", r.Status.Phase)
}

// move records a new phase. It is one write.
func (c *Controller) move(ctx context.Context, r *v1.ModelRelease, p v1.Phase, reason, message string) error {
	now := metav1.NewTime(c.Now())
	r.Status.Phase, r.Status.Reason, r.Status.Message, r.Status.Since = p, reason, message, &now
	if p == v1.Released {
		at := metav1.NewMicroTime(c.Now())
		r.Status.ReleasedAt = &at
	}
	slog.Info("phase", "release", r.Name, "phase", p, "reason", reason, "message", message)
	return c.Cluster.SaveStatus(ctx, r)
}

// pending waits until no other release is working on the route. One at a time
// is what makes "the other slot is free" true.
func (c *Controller) pending(ctx context.Context, r *v1.ModelRelease, all []v1.ModelRelease) error {
	for _, o := range all {
		if o.Name == r.Name || o.Spec.Route != r.Spec.Route || o.Status.Phase.Done() {
			continue
		}
		busy := o.Status.Phase != "" && o.Status.Phase != v1.Pending
		older := o.CreationTimestamp.Before(&r.CreationTimestamp) ||
			o.CreationTimestamp.Equal(&r.CreationTimestamp) && o.Name < r.Name
		if busy || older {
			if r.Status.Phase == v1.Pending {
				return nil
			}
			return c.move(ctx, r, v1.Pending, "RouteBusy", "waiting for "+o.Name)
		}
	}
	return c.move(ctx, r, v1.Verifying, "", "")
}

func (c *Controller) verifying(ctx context.Context, r *v1.ModelRelease) error {
	state, message, err := c.ensureJob(ctx, r, "verify")
	switch {
	case err != nil || state == JobRunning:
		return err
	case state == JobMismatch:
		return c.move(ctx, r, v1.Rejected, "DigestMismatch", message)
	case state == JobFailed:
		// The file was not read to the end, so nothing is known about it.
		return c.move(ctx, r, v1.Rejected, "VerifyFailed", message)
	}
	r.Status.Job = ""
	return c.move(ctx, r, v1.Evaluating, "", "")
}

// stable is the release that serves now: the one released last.
func stable(all []v1.ModelRelease, route string) *v1.ModelRelease {
	var last *v1.ModelRelease
	for i := range all {
		r := &all[i]
		if r.Spec.Route != route || r.Status.Phase != v1.Released || r.Status.ReleasedAt == nil {
			continue
		}
		if last == nil || last.Status.ReleasedAt.Before(r.Status.ReleasedAt) {
			last = r
		}
	}
	return last
}

func (c *Controller) evaluating(ctx context.Context, r *v1.ModelRelease, all []v1.ModelRelease) error {
	// Results that were recorded are the evaluation. It is not run again.
	data, found, err := c.Cluster.Recorded(ctx, r)
	if err != nil {
		return err
	}
	if !found {
		state, message, err := c.ensureJob(ctx, r, "evaluate")
		switch {
		case err != nil || state == JobRunning:
			return err
		case state == JobFailed:
			return c.move(ctx, r, v1.Rejected, "EvaluationFailed", message)
		}
		shards, err := c.Cluster.Shards(ctx, r.Status.Job)
		if err != nil {
			return err
		}
		merged, err := gate.Merge(shards)
		if err != nil {
			// A finished Pod is gone and took its results with it. Run it all
			// again rather than judge part of the set.
			slog.Warn("incomplete results, running again", "release", r.Name, "error", err)
			return c.Cluster.DeleteJob(ctx, r.Status.Job)
		}
		if data, err = merged.Encode(); err != nil {
			return err
		}
		return c.Cluster.Record(ctx, r, data)
	}
	// Never compare with a release that does not serve.
	if base := stable(all, r.Spec.Route); base != nil {
		if stop, err := c.serving(ctx, r, base); stop {
			return err
		}
	}
	scores, why, err := c.judgeScores(ctx, r, all, data)
	if err != nil {
		return err
	}
	r.Status.Scores = &scores
	summary := fmt.Sprintf("against %q, drop in thousandths: accuracy %d, probability %d, answers %d; same choice %d",
		scores.Baseline, scores.AccuracyDrop, scores.GoldProbDrop, scores.ContainsDrop, scores.Agreement)
	if !scores.Pass {
		return c.move(ctx, r, v1.Rejected, why, summary)
	}
	return c.move(ctx, r, v1.Shifting, "", summary)
}

func (c *Controller) judgeScores(ctx context.Context, r *v1.ModelRelease, all []v1.ModelRelease, data string) (v1.Scores, string, error) {
	mine, err := gate.Decode(data)
	if err != nil {
		return v1.Scores{}, "", err
	}
	base := stable(all, r.Spec.Route)
	if base == nil {
		// Nothing serves yet, so there is nothing to be worse than.
		return v1.Scores{Model: r.Spec.Model, Pass: true, Agreement: 1000}, "", nil
	}
	s := v1.Scores{Model: r.Spec.Model, Baseline: base.Name}
	if base.Spec.Questions != r.Spec.Questions {
		return s, "OtherQuestionSet", nil
	}
	old, found, err := c.Cluster.Recorded(ctx, base)
	if err != nil || !found {
		return s, "", errors.Join(err, fmt.Errorf("the results of %s are gone", base.Name))
	}
	theirs, err := gate.Decode(old)
	if err != nil {
		return s, "", err
	}
	s, why, err := gate.Compare(theirs, mine, r.Spec.Margins, r.Spec.SameModel)
	s.Model, s.Baseline = r.Spec.Model, base.Name
	return s, why, err
}

// serving stops r for a person unless the slot of the release it is measured
// against is ready and runs that release. An older Released object stays behind
// when the serving one is deleted, and its slot may be empty or another's.
func (c *Controller) serving(ctx context.Context, r, base *v1.ModelRelease) (stop bool, err error) {
	slot := base.Status.Slot
	ready, err := c.Cluster.Ready(ctx, slot)
	if err != nil {
		return true, err
	}
	runs, err := c.Cluster.Runs(ctx, slot)
	if err != nil {
		return true, err
	}
	if ready && runs == base.Name {
		return false, nil
	}
	return true, c.move(ctx, r, v1.NeedsPerson, "UnknownServer", base.Name+" was released last, and "+slot+" is not serving it")
}

// weights writes the route, and stops for good if a person has taken it over:
// the controller does not fight them.
func (c *Controller) weights(ctx context.Context, r *v1.ModelRelease, slot string, percent int) (stop bool, err error) {
	err = c.Cluster.Weights(ctx, r.Spec.Route, slot, percent)
	if errors.Is(err, ErrTaken) {
		return true, c.move(ctx, r, v1.NeedsPerson, "RouteTaken", err.Error())
	}
	return err != nil, err
}

func (c *Controller) shifting(ctx context.Context, r *v1.ModelRelease, all []v1.ModelRelease) error {
	s := &r.Status
	// No traffic without a passed evaluation of exactly this file.
	if s.Scores == nil || !s.Scores.Pass || s.Scores.Model != r.Spec.Model {
		return c.move(ctx, r, v1.NeedsPerson, "NoPassedEvaluation", "shifting without a passed evaluation of this file")
	}
	old := stable(all, r.Spec.Route)
	// The release this one was compared with has been deleted. Which slot
	// serves is no longer known, so no weight is written.
	if b := s.Scores.Baseline; b != "" && (old == nil || old.Name != b) {
		return c.move(ctx, r, v1.NeedsPerson, "BaselineGone", "the release this one was compared with is gone")
	}
	if old == nil {
		return c.first(ctx, r)
	}
	slot := other(old.Status.Slot)
	if s.Slot != slot {
		s.Slot = slot
		return c.Cluster.SaveStatus(ctx, r)
	}
	if s.Rollback != "" {
		if stop, err := c.weights(ctx, r, slot, 0); stop {
			return err
		}
		if err := c.Cluster.Stop(ctx, slot); err != nil {
			return err
		}
		end := v1.RolledBack
		if s.Rollback == string(tooFew) {
			end = v1.NeedsPerson
		}
		s.Weight = 0
		return c.move(ctx, r, end, s.Rollback, s.Message)
	}
	// The last step was passed. The decision is in the status, so a controller
	// killed here stops the old copy and does not judge the step again.
	if s.Promote {
		if stop, err := c.weights(ctx, r, slot, s.Weight); stop {
			return err
		}
		if err := c.Cluster.Stop(ctx, other(slot)); err != nil {
			return err
		}
		return c.move(ctx, r, v1.Released, "", s.Message)
	}
	if s.Weight == 0 {
		if stop, err := c.serving(ctx, r, old); stop {
			return err
		}
		return c.prepare(ctx, r, slot)
	}
	if stop, err := c.weights(ctx, r, slot, s.Weight); stop {
		return err
	}
	// The gateway's counters are not enough on their own: a copy with no ready
	// Pod may get no requests counted at all, and nothing counted looks quiet.
	ready, err := c.Cluster.Ready(ctx, slot)
	if err != nil {
		return err
	}
	if !ready {
		s.Rollback, s.Message = "NotReady", fmt.Sprintf("at %d percent the candidate was no longer ready", s.Weight)
		return c.Cluster.SaveStatus(ctx, r)
	}
	now, err := c.Cluster.Counters(ctx, r.Spec.Route, slot, r.Spec.Traffic.LatencyLimitMs)
	if err != nil {
		return err
	}
	if s.Start == nil || now.Total < s.Start.Total { // a new step, or the gateway restarted
		s.Start, s.Seen = &now, &v1.Counters{}
		since := metav1.NewTime(c.Now())
		s.StepSince = &since
		return c.Cluster.SaveStatus(ctx, r)
	}
	seen := v1.Counters{Total: now.Total - s.Start.Total, Errors: now.Errors - s.Start.Errors, Slow: now.Slow - s.Start.Slow}
	age := c.Now().Sub(s.StepSince.Time)
	t := r.Spec.Traffic
	if age < time.Duration(t.HoldSeconds)*time.Second {
		return nil
	}
	said := fmt.Sprintf("at %d percent: %d requests, %d errors, %d slower than %d ms", s.Weight, seen.Total, seen.Errors, seen.Slow, t.LatencyLimitMs)
	switch verdict := judge(seen, t); verdict {
	case tooFew:
		if age < time.Duration(t.DeadlineSeconds)*time.Second {
			return nil
		}
		// No answer is not a good answer. Go back, and ask for a person.
		s.Rollback, s.Seen, s.Message = string(verdict), &seen, said
		return c.Cluster.SaveStatus(ctx, r)
	case healthy:
		slog.Info("step passed", "release", r.Name, "result", said)
		if s.Step+1 < len(t.Steps) {
			s.Step++
			s.Weight, s.Start, s.Seen, s.Message = t.Steps[s.Step], nil, &seen, said
			return c.Cluster.SaveStatus(ctx, r)
		}
		s.Promote, s.Seen, s.Message = true, &seen, said
		return c.Cluster.SaveStatus(ctx, r)
	default:
		slog.Info("step failed", "release", r.Name, "why", verdict, "result", said)
		s.Rollback, s.Seen, s.Message = string(verdict), &seen, said
		return c.Cluster.SaveStatus(ctx, r)
	}
}

// prepare starts the candidate, with the route confirmed to give it nothing.
func (c *Controller) prepare(ctx context.Context, r *v1.ModelRelease, slot string) error {
	// First the route: if a person holds it, the free slot may not be free.
	if stop, err := c.weights(ctx, r, slot, 0); stop {
		return err
	}
	if err := c.Cluster.Deploy(ctx, slot, r); err != nil {
		return err
	}
	ready, err := c.Cluster.Ready(ctx, slot)
	if err != nil {
		return err
	}
	if !ready {
		return c.neverReady(ctx, r, slot)
	}
	r.Status.Step, r.Status.Weight, r.Status.Start = 0, r.Spec.Traffic.Steps[0], nil
	return c.Cluster.SaveStatus(ctx, r)
}

// neverReady waits for a new copy until the deadline, then gives up on it.
func (c *Controller) neverReady(ctx context.Context, r *v1.ModelRelease, slot string) error {
	if c.Now().Sub(r.Status.Since.Time) < time.Duration(r.Spec.Traffic.DeadlineSeconds)*time.Second {
		return nil
	}
	if err := c.Cluster.Stop(ctx, slot); err != nil {
		return err
	}
	return c.move(ctx, r, v1.Rejected, "NeverReady", "the new copy did not become ready")
}

// first puts the first release of a route into service. There is nothing to
// compare with and nothing to fall back on, so there are no steps.
func (c *Controller) first(ctx context.Context, r *v1.ModelRelease) error {
	if r.Status.Slot == "" {
		for _, slot := range []string{Blue, Green} {
			// Something runs, but no release object says what. Do not guess.
			if ready, err := c.Cluster.Ready(ctx, slot); err != nil || ready {
				if err != nil {
					return err
				}
				return c.move(ctx, r, v1.NeedsPerson, "UnknownServer", slot+" runs and no Released object names it")
			}
		}
		r.Status.Slot = Blue
		return c.Cluster.SaveStatus(ctx, r)
	}
	slot := r.Status.Slot
	if err := c.Cluster.Deploy(ctx, slot, r); err != nil {
		return err
	}
	ready, err := c.Cluster.Ready(ctx, slot)
	if err != nil {
		return err
	}
	if !ready {
		return c.neverReady(ctx, r, slot)
	}
	if stop, err := c.weights(ctx, r, slot, 100); stop {
		return err
	}
	return c.move(ctx, r, v1.Released, "FirstRelease", "nothing served before it")
}
