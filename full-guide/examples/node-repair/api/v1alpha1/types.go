// Package v1alpha1 holds NodeRepair, one object per incident on one node.
// Everything the controller knows is in this object and in the Node, so a
// restarted controller reads them and carries on.
package v1alpha1

import (
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var (
	GroupVersion  = schema.GroupVersion{Group: "repair.bookstore.example", Version: "v1alpha1"}
	schemeBuilder = runtime.NewSchemeBuilder(func(s *runtime.Scheme) error {
		s.AddKnownTypes(GroupVersion, &NodeRepair{}, &NodeRepairList{})
		metav1.AddToGroupVersion(s, GroupVersion)
		return nil
	})
	AddToScheme = schemeBuilder.AddToScheme
)

type Phase string

const (
	Suspected   Phase = "Suspected" // the signal held; nothing done to the node yet
	Cordoned    Phase = "Cordoned"  // our taint is on; draining
	Drained     Phase = "Drained"   // the repair is being asked for
	Repaired    Phase = "Repaired"  // the acceptance Job is running
	Tested      Phase = "Tested"    // the Job passed; waiting to take the taint off
	Returned    Phase = "Returned"
	NeedsPerson Phase = "NeedsPerson" // stopped; status.reason says why
)

type Spec struct {
	NodeName string `json:"nodeName"`
	Pool     string `json:"pool"`
}

type Status struct {
	Phase   Phase  `json:"phase,omitempty"`
	Reason  string `json:"reason,omitempty"`
	Message string `json:"message,omitempty"`
	// PhaseSince is when the phase began. Every deadline is measured from it,
	// so a restart does not give a stuck repair more time.
	PhaseSince *metav1.Time `json:"phaseSince,omitempty"`
}

type NodeRepair struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              Spec   `json:"spec"`
	Status            Status `json:"status,omitempty"`
}

type NodeRepairList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []NodeRepair `json:"items"`
}

// The DeepCopy methods are written by hand so the module needs no generator.

func (in *NodeRepair) DeepCopy() *NodeRepair {
	out := *in
	out.ObjectMeta = *in.ObjectMeta.DeepCopy()
	out.Status.PhaseSince = in.Status.PhaseSince.DeepCopy()
	return &out
}

func (in *NodeRepair) DeepCopyObject() runtime.Object { return in.DeepCopy() }

func (in *NodeRepairList) DeepCopyObject() runtime.Object {
	out := *in
	out.ListMeta = *in.ListMeta.DeepCopy()
	out.Items = make([]NodeRepair, len(in.Items))
	for i := range in.Items {
		out.Items[i] = *in.Items[i].DeepCopy()
	}
	return &out
}
