package repair

import (
	"context"
	"fmt"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/yaml"

	v1 "bookstore.example/node-repair/api/v1alpha1"
)

// TemplateName is the ConfigMap, in the Jobs' namespace, whose key job.yaml is
// the acceptance Job (chapter 12.20 builds a real gate).
const TemplateName = "acceptance"

// requestRepair asks with the NodeRepair's UID as the key. Asking again, after a
// restart or on every poll, reads the same repair and starts no second one.
func (r *Reconciler) requestRepair(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	if r.late(rep, r.Cfg.RepairTimeout) {
		return r.move(ctx, rep, v1.NeedsPerson, "RepairTimeout", "the repair did not finish")
	}
	state, err := r.Service.Repair(ctx, string(rep.UID), node.Name)
	switch {
	case err != nil:
		return ctrl.Result{}, err
	case state == Done:
		return r.move(ctx, rep, v1.Repaired, "", "")
	case state == Failed:
		return r.move(ctx, rep, v1.NeedsPerson, "RepairFailed", "the repair service gave up")
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, nil
}

// test runs the acceptance Job on the node, once. A failure is not retried: a
// node that fails its test goes to a person, not round the loop.
func (r *Reconciler) test(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	name := fmt.Sprintf("accept-%.13s", rep.UID)
	var job batchv1.Job
	err := r.Live.Get(ctx, client.ObjectKey{Namespace: r.Cfg.Namespace, Name: name}, &job)
	if apierrors.IsNotFound(err) {
		if r.late(rep, r.Cfg.TestTimeout) {
			return r.move(ctx, rep, v1.NeedsPerson, "TestTimeout", "no acceptance Job could be made")
		}
		return ctrl.Result{RequeueAfter: r.Cfg.Poll}, r.createJob(ctx, node, rep, name)
	}
	if err != nil {
		return ctrl.Result{}, err
	}
	for _, c := range job.Status.Conditions {
		if c.Status != corev1.ConditionTrue {
			continue
		}
		switch c.Type {
		case batchv1.JobComplete:
			return r.move(ctx, rep, v1.Tested, "", "")
		case batchv1.JobFailed:
			return r.move(ctx, rep, v1.NeedsPerson, "TestFailed", "Job "+name+" failed")
		}
	}
	if r.late(rep, r.Cfg.TestTimeout) {
		return r.move(ctx, rep, v1.NeedsPerson, "TestTimeout", "Job "+name+" did not finish")
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, nil
}

func (r *Reconciler) createJob(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair, name string) error {
	var cm corev1.ConfigMap
	if err := r.Live.Get(ctx, client.ObjectKey{Namespace: r.Cfg.Namespace, Name: TemplateName}, &cm); err != nil {
		return err
	}
	var job batchv1.Job
	if err := yaml.UnmarshalStrict([]byte(cm.Data["job.yaml"]), &job); err != nil {
		return fmt.Errorf("acceptance template: %w", err)
	}
	job.ObjectMeta = metav1.ObjectMeta{Name: name, Namespace: r.Cfg.Namespace,
		OwnerReferences: []metav1.OwnerReference{*metav1.NewControllerRef(rep, v1.GroupVersion.WithKind("NodeRepair"))}}
	spec := &job.Spec.Template.Spec
	spec.NodeSelector = map[string]string{corev1.LabelHostname: node.Labels[corev1.LabelHostname]}
	// The node is tainted by us, and may have been cordoned by a person since.
	spec.Tolerations = append(spec.Tolerations,
		corev1.Toleration{Key: TaintKey, Operator: corev1.TolerationOpExists},
		corev1.Toleration{Key: corev1.TaintNodeUnschedulable, Operator: corev1.TolerationOpExists})
	return client.IgnoreAlreadyExists(r.Create(ctx, &job))
}
