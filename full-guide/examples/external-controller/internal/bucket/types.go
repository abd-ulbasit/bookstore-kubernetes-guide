// Package bucket is the CloudBucket API and its controller. A CloudBucket
// stands for a bucket in a cloud API outside the cluster. The types are
// written by hand and deep-copied through JSON, as in 11.14, so the lab needs
// no code generator; 11.02 shows the generated form.
package bucket

import (
	"encoding/json"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var GroupVersion = schema.GroupVersion{Group: "lab.bookstore.example", Version: "v1alpha1"}

const (
	Finalizer = "lab.bookstore.example/external-bucket"
	// OwnerTag is the tag the controller puts on what it creates and looks for
	// when it adopts: its value is "<namespace>/<name>" of the CloudBucket.
	OwnerTag = "lab.bookstore.example/owner"

	Delete, Orphan      = "Delete", "Orphan"
	Recreate, Report    = "Recreate", "Report"
	CondReady, CondSync = "Ready", "Synced"
)

type CloudBucketSpec struct {
	RetentionDays    int    `json:"retentionDays"`
	DeletionPolicy   string `json:"deletionPolicy,omitempty"`   // Delete (default) or Orphan
	OnExternalDelete string `json:"onExternalDelete,omitempty"` // Report (default) or Recreate
	AdoptExisting    bool   `json:"adoptExisting,omitempty"`
}

type CloudBucketStatus struct {
	ExternalID         string             `json:"externalID,omitempty"`
	OperationID        string             `json:"operationID,omitempty"`
	Incarnation        int                `json:"incarnation,omitempty"` // grows when the bucket is recreated
	Observed           bool               `json:"observed,omitempty"`    // a read has returned it at least once
	AcceptedAt         *metav1.Time       `json:"acceptedAt,omitempty"`
	RetentionDays      int                `json:"retentionDays,omitempty"`
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
}

type CloudBucket struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              CloudBucketSpec   `json:"spec"`
	Status            CloudBucketStatus `json:"status,omitempty"`
}

type CloudBucketList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []CloudBucket `json:"items"`
}

func (in *CloudBucket) DeepCopy() *CloudBucket {
	out := &CloudBucket{}
	b, _ := json.Marshal(in)
	_ = json.Unmarshal(b, out)
	return out
}

func (in *CloudBucket) DeepCopyObject() runtime.Object { return in.DeepCopy() }

func (in *CloudBucketList) DeepCopyObject() runtime.Object {
	out := &CloudBucketList{}
	b, _ := json.Marshal(in)
	_ = json.Unmarshal(b, out)
	return out
}

func AddToScheme(s *runtime.Scheme) error {
	s.AddKnownTypes(GroupVersion, &CloudBucket{}, &CloudBucketList{})
	metav1.AddToGroupVersion(s, GroupVersion)
	return nil
}
