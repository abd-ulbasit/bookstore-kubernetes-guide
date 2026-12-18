// Package shelf is the Shelf API and its controller. The types are written by
// hand and deep-copied through JSON so the lab needs no code generator;
// 11.02 shows the generated form (controller-gen) for a real operator.
package shelf

import (
	"encoding/json"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var GroupVersion = schema.GroupVersion{Group: "lab.bookstore.example", Version: "v1alpha1"}

type ShelfSpec struct {
	Title      string `json:"title"`
	IsbnSecret string `json:"isbnSecret"`
}

type ShelfStatus struct {
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	ConfigMapName      string             `json:"configMapName,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
}

type Shelf struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              ShelfSpec   `json:"spec"`
	Status            ShelfStatus `json:"status,omitempty"`
}

type ShelfList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []Shelf `json:"items"`
}

func (in *Shelf) DeepCopy() *Shelf {
	out := &Shelf{}
	b, _ := json.Marshal(in)
	_ = json.Unmarshal(b, out)
	return out
}

func (in *Shelf) DeepCopyObject() runtime.Object { return in.DeepCopy() }

func (in *ShelfStatus) DeepCopy() *ShelfStatus {
	out := &ShelfStatus{}
	b, _ := json.Marshal(in)
	_ = json.Unmarshal(b, out)
	return out
}

func (in *ShelfList) DeepCopyObject() runtime.Object {
	out := &ShelfList{}
	b, _ := json.Marshal(in)
	_ = json.Unmarshal(b, out)
	return out
}

func AddToScheme(s *runtime.Scheme) error {
	s.AddKnownTypes(GroupVersion, &Shelf{}, &ShelfList{})
	metav1.AddToGroupVersion(s, GroupVersion)
	return nil
}
