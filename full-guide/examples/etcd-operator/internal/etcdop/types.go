// Package etcdop is an operator for a quorum-based store: an EtcdCluster of
// three or five members. The types are written by hand and deep-copied through
// JSON so the lab needs no code generator; 11.02 shows the generated form.
package etcdop

import (
	"encoding/json"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var GroupVersion = schema.GroupVersion{Group: "etcd.lab.bookstore.example", Version: "v1alpha1"}

type EtcdClusterSpec struct {
	// Replicas is the number of voting members. The CRD admits odd numbers only.
	Replicas int32 `json:"replicas"`
	// Image is the full etcd image reference, pinned by digest.
	Image string `json:"image"`
	// Version is the etcd version the image runs, such as 3.7.0. The operator
	// compares it with what the members report before it changes any Pod.
	Version string `json:"version"`
	// StorageSize is the size of each member's volume.
	StorageSize string `json:"storageSize"`
	// TLSSecret holds ca.crt, tls.crt and tls.key for client and peer traffic.
	TLSSecret string      `json:"tlsSecret"`
	Backup    *BackupSpec `json:"backup,omitempty"`
}

type BackupSpec struct {
	// Schedule is a cron expression; the operator owns a CronJob that runs it.
	Schedule string `json:"schedule"`
}

type MemberStatus struct {
	Name    string `json:"name"`
	ID      string `json:"id,omitempty"`
	Learner bool   `json:"learner,omitempty"`
	Healthy bool   `json:"healthy"`
	Leader  bool   `json:"leader,omitempty"`
	Version string `json:"version,omitempty"`
}

type EtcdClusterStatus struct {
	ObservedGeneration int64 `json:"observedGeneration,omitempty"`
	// Bootstrapped turns true once the first members have been created. After
	// that the operator never bootstraps again: a cluster that lost everything
	// is restored from a snapshot, not recreated empty.
	Bootstrapped bool `json:"bootstrapped,omitempty"`
	// NextMember is the next member number. It only grows, so a replacement
	// member never takes the name or the volume of one that was removed.
	NextMember int32 `json:"nextMember,omitempty"`
	// Step names the operation in progress, for the people reading the status.
	// The operator decides from what it observes, not from this field.
	Step string `json:"step,omitempty"`
	// Leader is the member ID the operator last saw leading.
	Leader string `json:"leader,omitempty"`
	// LastChange is when the operator last changed anything or saw the leader
	// change. The next step waits until it is older than the settle time.
	LastChange *metav1.Time       `json:"lastChange,omitempty"`
	Members    []MemberStatus     `json:"members,omitempty"`
	Conditions []metav1.Condition `json:"conditions,omitempty"`
}

type EtcdCluster struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              EtcdClusterSpec   `json:"spec"`
	Status            EtcdClusterStatus `json:"status,omitempty"`
}

type EtcdClusterList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []EtcdCluster `json:"items"`
}

func (in *EtcdCluster) DeepCopy() *EtcdCluster {
	out := &EtcdCluster{}
	b, _ := json.Marshal(in)
	_ = json.Unmarshal(b, out)
	return out
}

func (in *EtcdCluster) DeepCopyObject() runtime.Object { return in.DeepCopy() }

func (in *EtcdClusterList) DeepCopyObject() runtime.Object {
	out := &EtcdClusterList{}
	b, _ := json.Marshal(in)
	_ = json.Unmarshal(b, out)
	return out
}

func AddToScheme(s *runtime.Scheme) error {
	s.AddKnownTypes(GroupVersion, &EtcdCluster{}, &EtcdClusterList{})
	metav1.AddToGroupVersion(s, GroupVersion)
	return nil
}
