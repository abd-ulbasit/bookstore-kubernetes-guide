package etcdop

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// Reconciler drives an EtcdCluster one safe step per pass.
//
// It keeps nothing between passes. Each pass reads the member list from etcd,
// the Pods and volumes from the API server (uncached, because a stale read here
// could remove a healthy member), and the status, then asks Plan for the next
// step and does it. A pass that dies half way leaves state that the next pass
// reads and finishes.
type Reconciler struct {
	client.Client
	APIReader client.Reader
	// NewEtcd connects to the named members. The tests replace it.
	NewEtcd func(c *EtcdCluster, names []string) (Etcd, error)
	// Settle is how long the cluster must have been quiet (no change by the
	// operator, no new leader) before an upgrade touches the next member.
	Settle time.Duration
	Now    func() time.Time
}

func (r *Reconciler) now() time.Time {
	if r.Now != nil {
		return r.Now()
	}
	return time.Now()
}

func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	log := ctrl.LoggerFrom(ctx)
	var c EtcdCluster
	if err := r.Get(ctx, req.NamespacedName, &c); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	if !c.DeletionTimestamp.IsZero() {
		return ctrl.Result{}, nil
	}
	n := Naming{Cluster: c.Name, Namespace: c.Namespace}
	st := &c.Status

	if err := r.ensureServices(ctx, &c); err != nil {
		return ctrl.Result{}, err
	}
	o, e, err := r.observe(ctx, &c, n)
	if err != nil {
		return ctrl.Result{}, err
	}
	if e != nil {
		defer e.Close()
	}
	now := r.now()
	if o.LeaderID != 0 {
		if id := fmt.Sprintf("%x", o.LeaderID); st.Leader != id {
			if st.Leader != "" {
				st.LastChange = &metav1.Time{Time: now}
			}
			st.Leader = id
		}
	}
	o.Settled = st.LastChange == nil || now.Sub(st.LastChange.Time) >= r.Settle

	// The highest member number seen is written down before any step, so a number
	// that a removal frees is never handed to a new member. A failed add does not
	// spend a number: only names that exist raise it.
	if m := int32(nextMember(&c, o)); m > st.NextMember {
		st.NextMember = m
		if err := r.Status().Update(ctx, &c); err != nil {
			if apierrors.IsConflict(err) {
				return ctrl.Result{RequeueAfter: 500 * time.Millisecond}, nil
			}
			return ctrl.Result{}, err
		}
	}

	act := Plan(Desired{Replicas: int(c.Spec.Replicas), Image: c.Spec.Image, Version: c.Spec.Version}, o)
	var execErr error
	switch act.Kind {
	case Idle, Wait, Blocked:
	default:
		execErr = r.execute(ctx, &c, n, o, e, &act)
		if execErr == nil && act.Kind != Wait {
			// Logged after the step succeeded, so the log is the list of steps taken.
			log.Info("action", "action", string(act.Kind), "member", act.Member, "why", act.Message)
			st.LastChange = &metav1.Time{Time: now}
		}
	}
	if err := r.syncPDB(ctx, &c, o); err != nil && execErr == nil {
		execErr = err
	}
	r.fillStatus(&c, o, act, execErr)
	if err := r.Status().Update(ctx, &c); err != nil {
		// The cached copy of the cluster was behind our own last write: read again.
		if apierrors.IsConflict(err) {
			return ctrl.Result{RequeueAfter: 500 * time.Millisecond}, nil
		}
		return ctrl.Result{}, err
	}
	if execErr != nil {
		return ctrl.Result{}, execErr
	}
	switch act.Kind {
	case Idle:
		return ctrl.Result{RequeueAfter: 20 * time.Second}, nil
	case Wait, Blocked:
		return ctrl.Result{RequeueAfter: 3 * time.Second}, nil
	}
	return ctrl.Result{RequeueAfter: time.Second}, nil
}

// observe reads everything Plan needs. It returns a connected Etcd, or nil
// when there is nothing to ask yet.
func (r *Reconciler) observe(ctx context.Context, c *EtcdCluster, n Naming) (Observed, Etcd, error) {
	o := Observed{Bootstrapped: c.Status.Bootstrapped, Pods: map[string]PodState{}, PVCs: map[string]bool{}}
	var pods corev1.PodList
	if err := r.APIReader.List(ctx, &pods, client.InNamespace(c.Namespace), client.MatchingLabels(clusterLabels(c))); err != nil {
		return o, nil, err
	}
	for _, p := range pods.Items {
		o.Pods[p.Labels[labelMember]] = PodState{Terminating: p.DeletionTimestamp != nil, Image: p.Spec.Containers[0].Image}
	}
	var pvcs corev1.PersistentVolumeClaimList
	if err := r.APIReader.List(ctx, &pvcs, client.InNamespace(c.Namespace), client.MatchingLabels(clusterLabels(c))); err != nil {
		return o, nil, err
	}
	for _, p := range pvcs.Items {
		if m := p.Labels[labelMember]; m != "backup" {
			o.PVCs[m] = p.DeletionTimestamp.IsZero()
		}
	}
	if !c.Status.Bootstrapped {
		return o, nil, nil
	}
	// Dial the voting members the last pass saw; a learner may refuse requests.
	var names []string
	for _, m := range c.Status.Members {
		if !m.Learner {
			names = append(names, m.Name)
		}
	}
	if len(names) == 0 {
		names = sortedKeys(o.Pods)
	}
	e, err := r.NewEtcd(c, names)
	if err != nil {
		return o, nil, err
	}
	lctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	ms, err := e.Members(lctx)
	if err != nil {
		return o, e, nil
	}
	o.Reachable, o.Members = true, ms
	o.Health = statusAll(lctx, e, ms)
	votes := map[uint64]int{}
	for _, h := range o.Health {
		if h.Leader != 0 {
			votes[h.Leader]++
		}
	}
	best := 0
	for id, v := range votes {
		if v > best {
			o.LeaderID, best = id, v
		}
	}
	return o, e, nil
}

func (r *Reconciler) execute(ctx context.Context, c *EtcdCluster, n Naming, o Observed, e Etcd, act *Action) error {
	switch act.Kind {
	case Bootstrap:
		var names []string
		for i := range int(c.Spec.Replicas) {
			names = append(names, fmt.Sprintf("%s-%d", c.Name, i))
		}
		for _, nm := range names {
			if err := r.createMember(ctx, c, n, nm, "new", names); err != nil {
				return err
			}
		}
		c.Status.Bootstrapped, c.Status.NextMember = true, c.Spec.Replicas
	case CreatePod:
		names := []string{act.Member}
		for _, m := range o.Members {
			names = append(names, m.Name)
		}
		for nm := range o.PVCs {
			names = append(names, nm)
		}
		return r.createMember(ctx, c, n, act.Member, "existing", dedupe(names))
	case AddLearner:
		next := nextMember(c, o)
		act.Member = fmt.Sprintf("%s-%d", c.Name, next)
		if _, err := e.AddLearner(ctx, act.Member); err != nil {
			return err
		}
		c.Status.NextMember = int32(next + 1)
	case Promote:
		if err := e.Promote(ctx, act.ID); errors.Is(err, ErrLearnerNotReady) {
			act.Kind, act.Message = Wait, "learner "+act.Member+" has not caught up yet"
		} else if err != nil {
			return err
		}
	case RemoveMember:
		return e.Remove(ctx, act.ID)
	case DeletePod:
		return client.IgnoreNotFound(r.Delete(ctx, &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: act.Member, Namespace: c.Namespace}}))
	case DeletePVC:
		return client.IgnoreNotFound(r.Delete(ctx, &corev1.PersistentVolumeClaim{ObjectMeta: metav1.ObjectMeta{Name: pvcName(act.Member), Namespace: c.Namespace}}))
	case MoveLeader:
		return e.MoveLeader(ctx, memberByID(o.Members, act.ID), act.To)
	case UpdateImage:
		var p corev1.Pod
		if err := r.APIReader.Get(ctx, client.ObjectKey{Namespace: c.Namespace, Name: act.Member}, &p); err != nil {
			return err
		}
		patch := client.MergeFrom(p.DeepCopy())
		p.Spec.Containers[0].Image = c.Spec.Image
		return r.Patch(ctx, &p, patch)
	}
	return nil
}

// createMember makes a member's volume and Pod. It is safe to run twice.
func (r *Reconciler) createMember(ctx context.Context, c *EtcdCluster, n Naming, member, state string, names []string) error {
	for _, obj := range []client.Object{buildPVC(c, member), buildPod(c, n, member, state, names)} {
		if err := r.Create(ctx, obj); err != nil && !apierrors.IsAlreadyExists(err) {
			return err
		}
	}
	return nil
}

func (r *Reconciler) ensureServices(ctx context.Context, c *EtcdCluster) error {
	objs := []client.Object{buildService(c), buildClientService(c)}
	if c.Spec.Backup != nil {
		objs = append(objs, backupPVC(c))
	}
	for _, obj := range objs {
		if err := r.Create(ctx, obj); err != nil && !apierrors.IsAlreadyExists(err) {
			return err
		}
	}
	if c.Spec.Backup == nil {
		return nil
	}
	want := buildBackup(c, Naming{Cluster: c.Name, Namespace: c.Namespace})
	var have batchv1.CronJob
	err := r.Get(ctx, client.ObjectKeyFromObject(want), &have)
	if apierrors.IsNotFound(err) {
		return r.Create(ctx, want)
	}
	if err != nil {
		return err
	}
	if !equality.Semantic.DeepEqual(have.Spec.Schedule, want.Spec.Schedule) || have.Spec.JobTemplate.Spec.Template.Spec.InitContainers[0].Image != c.Spec.Image {
		have.Spec = want.Spec
		return r.Update(ctx, &have)
	}
	return nil
}

// syncPDB sizes the budget by quorum of the voting members.
func (r *Reconciler) syncPDB(ctx context.Context, c *EtcdCluster, o Observed) error {
	voting := len(votingMembers(o.Members))
	if !o.Reachable {
		voting = int(c.Spec.Replicas)
	}
	want := buildPDB(c, voting)
	var have policyv1.PodDisruptionBudget
	err := r.Get(ctx, client.ObjectKeyFromObject(want), &have)
	if apierrors.IsNotFound(err) {
		return r.Create(ctx, want)
	}
	if err != nil {
		return err
	}
	if have.Spec.MinAvailable == nil || *have.Spec.MinAvailable != *want.Spec.MinAvailable {
		have.Spec.MinAvailable = want.Spec.MinAvailable
		return r.Update(ctx, &have)
	}
	return nil
}

func (r *Reconciler) fillStatus(c *EtcdCluster, o Observed, act Action, execErr error) {
	st := &c.Status
	st.ObservedGeneration = c.Generation
	if o.Reachable {
		st.Members = nil
		for _, m := range sortedMembers(o.Members) {
			h, ok := o.Health[m.ID]
			st.Members = append(st.Members, MemberStatus{Name: m.Name, ID: fmt.Sprintf("%x", m.ID), Learner: m.Learner, Healthy: ok, Leader: m.ID == o.LeaderID, Version: h.Version})
		}
	}
	healthy, voting := 0, 0
	for _, m := range st.Members {
		if !m.Learner {
			voting++
			if m.Healthy {
				healthy++
			}
		}
	}
	avail := metav1.Condition{Type: "Available", Status: metav1.ConditionFalse, Reason: "NoQuorum", Message: fmt.Sprintf("%d of %d voting members healthy; quorum is %d", healthy, voting, Quorum(voting))}
	if o.Reachable && voting > 0 && healthy >= Quorum(voting) {
		avail.Status, avail.Reason = metav1.ConditionTrue, "QuorumHealthy"
	}
	progressing := metav1.Condition{Type: "Progressing", Status: metav1.ConditionFalse, Reason: "Idle", Message: act.Message}
	if act.Kind != Idle && act.Kind != Blocked {
		progressing.Status, progressing.Reason = metav1.ConditionTrue, reason(act.Kind)
	}
	blocked := metav1.Condition{Type: "Blocked", Status: metav1.ConditionFalse, Reason: "NothingBlocked", Message: "no step is being refused"}
	if act.Kind == Blocked {
		blocked.Status, blocked.Reason, blocked.Message = metav1.ConditionTrue, act.Reason, act.Message
	}
	if execErr != nil {
		progressing.Status, progressing.Reason, progressing.Message = metav1.ConditionTrue, "StepFailed", execErr.Error()
	}
	for _, cond := range []metav1.Condition{avail, progressing, blocked} {
		cond.ObservedGeneration = c.Generation
		meta.SetStatusCondition(&st.Conditions, cond)
	}
	st.Step = ""
	if act.Kind != Idle {
		st.Step = string(act.Kind) + ": " + act.Message
	}
}

func reason(k Kind) string {
	var b strings.Builder
	for _, p := range strings.Split(string(k), "-") {
		b.WriteString(strings.ToUpper(p[:1]) + p[1:])
	}
	return b.String()
}

// nextMember is the number for a new member: never below what the status
// remembers, and above every name the members, Pods and volumes already use.
func nextMember(c *EtcdCluster, o Observed) int {
	next := int(c.Status.NextMember)
	bump := func(name string) {
		if i := strings.LastIndex(name, "-"); i >= 0 {
			if v, err := strconv.Atoi(name[i+1:]); err == nil && v+1 > next {
				next = v + 1
			}
		}
	}
	for _, m := range o.Members {
		bump(m.Name)
	}
	for nm := range o.Pods {
		bump(nm)
	}
	for nm := range o.PVCs {
		bump(nm)
	}
	return next
}

func memberByID(ms []Member, id uint64) string {
	for _, m := range ms {
		if m.ID == id {
			return m.Name
		}
	}
	return ""
}

func dedupe(in []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range in {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return sortedList(out)
}

func sortedList(in []string) []string {
	m := map[string]bool{}
	for _, s := range in {
		m[s] = true
	}
	return sortedKeys(m)
}

func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).For(&EtcdCluster{}).Owns(&corev1.Pod{}).Named("etcdcluster").Complete(r)
}
