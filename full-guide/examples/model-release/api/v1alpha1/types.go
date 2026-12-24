// Package v1alpha1 holds ModelRelease, one object per attempt to put a model
// file into service. Everything the controller knows is in this object, its
// result ConfigMap, its Jobs and the HTTPRoute, so a restarted controller reads
// them and carries on.
package v1alpha1

import (
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var (
	GroupVersion  = schema.GroupVersion{Group: "release.bookstore.example", Version: "v1alpha1"}
	schemeBuilder = runtime.NewSchemeBuilder(func(s *runtime.Scheme) error {
		s.AddKnownTypes(GroupVersion, &ModelRelease{}, &ModelReleaseList{})
		metav1.AddToGroupVersion(s, GroupVersion)
		return nil
	})
	AddToScheme = schemeBuilder.AddToScheme
)

type Phase string

const (
	Pending     Phase = "Pending"     // waiting for the route to be free
	Verifying   Phase = "Verifying"   // is the file the one the spec names?
	Evaluating  Phase = "Evaluating"  // the gate
	Shifting    Phase = "Shifting"    // traffic moves step by step
	Released    Phase = "Released"    // it serves all traffic
	Rejected    Phase = "Rejected"    // stopped before any traffic
	RolledBack  Phase = "RolledBack"  // it had traffic and lost it
	NeedsPerson Phase = "NeedsPerson" // stopped; status.reason says why
)

// Done reports whether the controller has nothing more to do with the object.
func (p Phase) Done() bool {
	return p == Released || p == Rejected || p == RolledBack || p == NeedsPerson
}

// Margins are how much worse than the running release a candidate may be, in
// thousandths. They are a policy choice, not a measurement of noise.
type Margins struct {
	Accuracy        int `json:"accuracy"`        // multiple choice: share of right answers
	GoldProbability int `json:"goldProbability"` // mean probability of the right choice
	Contains        int `json:"contains"`        // short answers that contain a right answer
	Agreement       int `json:"agreement"`       // sameModel only: share of equal choices, at least
}

// Traffic is how the weights move and what stops them.
type Traffic struct {
	Steps           []int `json:"steps"` // percent for the candidate, ends at 100
	HoldSeconds     int   `json:"holdSeconds"`
	DeadlineSeconds int   `json:"deadlineSeconds"`
	MinRequests     int   `json:"minRequests"`
	LatencyLimitMs  int   `json:"latencyLimitMs"` // a slower request counts as slow
	MaxSlowPercent  int   `json:"maxSlowPercent"`
	MaxErrorPercent int   `json:"maxErrorPercent"`
}

type Spec struct {
	Route     string  `json:"route"`     // the HTTPRoute whose weights this release moves
	Model     string  `json:"model"`     // sha256 of the model file
	Image     string  `json:"image"`     // engine image, by digest
	Questions string  `json:"questions"` // sha256 of the question set
	SameModel bool    `json:"sameModel"` // the release claims to be a repackaged copy
	CPU       string  `json:"cpu"`       // CPU limit of the serving copy
	Margins   Margins `json:"margins"`
	Traffic   Traffic `json:"traffic"`
	Paused    bool    `json:"paused,omitempty"` // the one field that may change
}

// Scores is the verdict of the gate: candidate against the running release.
type Scores struct {
	Model        string `json:"model"`    // the digest that was evaluated
	Baseline     string `json:"baseline"` // the release compared with, empty for the first one
	Pass         bool   `json:"pass"`
	AccuracyDrop int    `json:"accuracyDrop"` // thousandths, negative is better
	GoldProbDrop int    `json:"goldProbabilityDrop"`
	ContainsDrop int    `json:"containsDrop"`
	Agreement    int    `json:"agreement"`
}

// Counters are the gateway's running totals for one backend.
type Counters struct {
	Total  int `json:"total"`
	Errors int `json:"errors"`
	Slow   int `json:"slow"`
}

type Status struct {
	Phase   Phase        `json:"phase,omitempty"`
	Reason  string       `json:"reason,omitempty"`
	Message string       `json:"message,omitempty"`
	Since   *metav1.Time `json:"since,omitempty"` // when the phase began
	Job     string       `json:"job,omitempty"`
	Scores  *Scores      `json:"scores,omitempty"`
	Slot    string       `json:"slot,omitempty"` // blue or green
	// The traffic step: Weight is what the candidate should have now.
	Step      int          `json:"step,omitempty"`
	Weight    int          `json:"weight,omitempty"`
	StepSince *metav1.Time `json:"stepSince,omitempty"`
	Start     *Counters    `json:"start,omitempty"` // the gateway's totals when the step began
	Seen      *Counters    `json:"seen,omitempty"`  // requests met since then
	// Rollback is the decision to go back. It is saved before anything is
	// changed, so a restart cannot forget it.
	Rollback string `json:"rollback,omitempty"`
	// Promote is the decision that the last step passed. It too is saved before
	// the old copy is stopped.
	Promote    bool              `json:"promote,omitempty"`
	ReleasedAt *metav1.MicroTime `json:"releasedAt,omitempty"`
}

type ModelRelease struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              Spec   `json:"spec"`
	Status            Status `json:"status,omitempty"`
}

type ModelReleaseList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []ModelRelease `json:"items"`
}

// The DeepCopy methods are written by hand so the module needs no generator.

func (in *ModelRelease) DeepCopy() *ModelRelease {
	out := *in
	out.ObjectMeta = *in.ObjectMeta.DeepCopy()
	out.Spec.Traffic.Steps = append([]int(nil), in.Spec.Traffic.Steps...)
	s := &out.Status
	s.Since, s.StepSince = s.Since.DeepCopy(), s.StepSince.DeepCopy()
	s.ReleasedAt = s.ReleasedAt.DeepCopy()
	s.Scores, s.Start, s.Seen = clone(s.Scores), clone(s.Start), clone(s.Seen)
	return &out
}

func clone[T any](p *T) *T {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

func (in *ModelRelease) DeepCopyObject() runtime.Object { return in.DeepCopy() }

func (in *ModelReleaseList) DeepCopyObject() runtime.Object {
	out := *in
	out.ListMeta = *in.ListMeta.DeepCopy()
	out.Items = make([]ModelRelease, len(in.Items))
	for i := range in.Items {
		out.Items[i] = *in.Items[i].DeepCopy()
	}
	return &out
}
