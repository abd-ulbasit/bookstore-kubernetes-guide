package release

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/controller-runtime/pkg/client"

	v1 "bookstore.example/model-release/api/v1alpha1"
	"bookstore.example/model-release/internal/gate"
)

// Manager is the field manager of everything the controller applies.
const Manager = "model-release"

const (
	shards     = 4
	parallel   = 2
	modelsDir  = "/models"
	resultsKey = "results"
)

// Kube is the real Cluster. Client must read from the API server, not from a
// cache: the decisions depend on what was written a moment ago.
type Kube struct {
	Client    client.Client
	Namespace string // the releases, the route and the two slots
	EvalNS    string // Jobs and results, a namespace with no network at all
	Gateway   string
	Scorer    string // the image with the scorer in it
	StatsURL  string // the gateway proxy's Prometheus page
}

func (k *Kube) Releases(ctx context.Context) ([]v1.ModelRelease, error) {
	var l v1.ModelReleaseList
	err := k.Client.List(ctx, &l, client.InNamespace(k.Namespace))
	return l.Items, err
}

func (k *Kube) SaveStatus(ctx context.Context, r *v1.ModelRelease) error {
	return k.Client.Status().Update(ctx, r)
}

// contain is the baseline every evaluation container carries.
func contain(c corev1.Container) corev1.Container {
	no, yes := false, true
	c.SecurityContext = &corev1.SecurityContext{AllowPrivilegeEscalation: &no, ReadOnlyRootFilesystem: &yes,
		Capabilities: &corev1.Capabilities{Drop: []corev1.Capability{"ALL"}}}
	c.VolumeMounts = []corev1.VolumeMount{{Name: "models", MountPath: modelsDir, ReadOnly: true}}
	return c
}

func memory(request, limit, cpu string) corev1.ResourceRequirements {
	return corev1.ResourceRequirements{
		Requests: corev1.ResourceList{"cpu": resource.MustParse(cpu), "memory": resource.MustParse(request)},
		Limits:   corev1.ResourceList{"memory": resource.MustParse(limit)},
	}
}

func modelFile(r *v1.ModelRelease) string     { return modelsDir + "/" + r.Spec.Model + ".gguf" }
func questionsFile(r *v1.ModelRelease) string { return modelsDir + "/" + r.Spec.Questions + ".json" }

// job builds the two Jobs. Neither has a token, and the namespace's
// NetworkPolicy gives them no network: a model file is untrusted input, and
// what parses it can reach nothing.
func (k *Kube) job(r *v1.ModelRelease, kind string) *batchv1.Job {
	no, yes, uid := false, true, int64(65532)
	verify := contain(corev1.Container{Name: "verify", Image: k.Scorer, Command: []string{"/scorer"},
		Args:      []string{"verify", modelFile(r), r.Spec.Model, questionsFile(r), r.Spec.Questions},
		Resources: memory("32Mi", "128Mi", "200m")})
	pod := corev1.PodSpec{
		RestartPolicy: corev1.RestartPolicyNever, AutomountServiceAccountToken: &no, EnableServiceLinks: &no,
		SecurityContext: &corev1.PodSecurityContext{RunAsNonRoot: &yes, RunAsUser: &uid, RunAsGroup: &uid,
			SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault}},
		Volumes: []corev1.Volume{{Name: "models", VolumeSource: corev1.VolumeSource{
			PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "models", ReadOnly: true}}}},
		Containers: []corev1.Container{verify},
	}
	one, backoff, deadline := int32(1), int32(2), int64(600)
	spec := batchv1.JobSpec{BackoffLimit: &backoff, ActiveDeadlineSeconds: &deadline,
		Completions: &one, Parallelism: &one}
	if kind == "verify" {
		// An evicted or killed Pod is tried again. A wrong digest is not: it
		// does not become right on a second try.
		spec.PodFailurePolicy = &batchv1.PodFailurePolicy{Rules: []batchv1.PodFailurePolicyRule{{
			Action: batchv1.PodFailurePolicyActionFailJob,
			OnExitCodes: &batchv1.PodFailurePolicyOnExitCodesRequirement{ContainerName: &verify.Name,
				Operator: batchv1.PodFailurePolicyOnExitCodesOpIn, Values: []int32{gate.MismatchExit}}}}}
	} else {
		n, p, indexed := int32(shards), int32(parallel), batchv1.IndexedCompletion
		spec.Completions, spec.Parallelism, spec.CompletionMode = &n, &p, &indexed
		always := corev1.ContainerRestartPolicyAlways
		engine := contain(corev1.Container{Name: "engine", Image: r.Spec.Image, RestartPolicy: &always,
			Args: []string{"-m", modelFile(r), "--host", "127.0.0.1", "--port", "8080",
				"-c", "4096", "-np", "4", "-t", "2", "--cache-ram", "0"},
			Resources: memory("512Mi", "1Gi", "200m")})
		score := contain(corev1.Container{Name: "score", Image: k.Scorer, Command: []string{"/scorer"},
			Args: []string{"score", "--questions", questionsFile(r), "--shard", "$(JOB_COMPLETION_INDEX)",
				"--shards", strconv.Itoa(shards), "--out", "/dev/termination-log"},
			Resources: memory("32Mi", "128Mi", "100m")})
		pod.InitContainers = []corev1.Container{verify, engine}
		pod.Containers = []corev1.Container{score}
	}
	spec.Template = corev1.PodTemplateSpec{
		ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"app": "evaluation"}}, Spec: pod}
	return &batchv1.Job{ObjectMeta: metav1.ObjectMeta{Namespace: k.EvalNS,
		Labels: map[string]string{"release": r.Name}}, Spec: spec}
}

func (k *Kube) Job(ctx context.Context, r *v1.ModelRelease, kind, name string) (string, JobState, string, error) {
	var j batchv1.Job
	err := client.IgnoreNotFound(k.Client.Get(ctx, client.ObjectKey{Namespace: k.EvalNS, Name: name}, &j))
	if name == "" || err == nil && j.Name == "" {
		n := k.job(r, kind)
		n.Name = name
		if name == "" {
			n.GenerateName = r.Name + "-" + kind + "-"
		}
		if err := k.Client.Create(ctx, n); err != nil && !apierrors.IsAlreadyExists(err) {
			return name, JobRunning, "", err
		}
		return n.Name, JobRunning, "", nil
	}
	if err != nil {
		return name, JobRunning, "", err
	}
	for _, c := range j.Status.Conditions {
		if c.Status != corev1.ConditionTrue {
			continue
		}
		switch c.Type {
		case batchv1.JobComplete:
			return name, JobSucceeded, "", nil
		case batchv1.JobFailed:
			state := JobFailed
			if c.Reason == batchv1.JobReasonPodFailurePolicy {
				state = JobMismatch
			}
			return name, state, k.why(ctx, name, c.Message), nil
		}
	}
	return name, JobRunning, "", nil
}

func (k *Kube) pods(ctx context.Context, job string) ([]corev1.Pod, error) {
	var l corev1.PodList
	err := k.Client.List(ctx, &l, client.InNamespace(k.EvalNS), client.MatchingLabels{"job-name": job})
	return l.Items, err
}

// why is what a failed container said, or the Job's own message.
func (k *Kube) why(ctx context.Context, job, message string) string {
	pods, _ := k.pods(ctx, job)
	for _, p := range pods {
		for _, s := range slices.Concat(p.Status.InitContainerStatuses, p.Status.ContainerStatuses) {
			if t := s.State.Terminated; t != nil && t.ExitCode != 0 && t.Message != "" {
				return s.Name + ": " + t.Message
			}
		}
	}
	return message
}

// Shards reads what each succeeded Pod left in its termination message. A shard
// that was killed and repeated has one succeeded Pod, so nothing counts twice.
func (k *Kube) Shards(ctx context.Context, job string) ([]string, error) {
	pods, err := k.pods(ctx, job)
	out := make([]string, shards)
	for _, p := range pods {
		i, e := strconv.Atoi(p.Annotations["batch.kubernetes.io/job-completion-index"])
		if e != nil || i < 0 || i >= shards || p.Status.Phase != corev1.PodSucceeded {
			continue
		}
		for _, s := range p.Status.ContainerStatuses {
			if t := s.State.Terminated; s.Name == "score" && t != nil {
				out[i] = t.Message
			}
		}
	}
	return out, err
}

func (k *Kube) DeleteJob(ctx context.Context, job string) error {
	j := &batchv1.Job{ObjectMeta: metav1.ObjectMeta{Namespace: k.EvalNS, Name: job}}
	return client.IgnoreNotFound(k.Client.Delete(ctx, j, client.PropagationPolicy(metav1.DeletePropagationBackground)))
}

func resultsName(r *v1.ModelRelease) string { return r.Name + "-results-" + key(r) }

// Record writes the results into an immutable ConfigMap. A ConfigMap holds
// 1 MiB; these take five bytes a multiple choice question and one a short one.
func (k *Kube) Record(ctx context.Context, r *v1.ModelRelease, results string) error {
	yes := true
	err := k.Client.Create(ctx, &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Namespace: k.EvalNS, Name: resultsName(r)},
		Immutable:  &yes, Data: map[string]string{resultsKey: results}})
	if apierrors.IsAlreadyExists(err) {
		return nil
	}
	return err
}

func (k *Kube) Recorded(ctx context.Context, r *v1.ModelRelease) (string, bool, error) {
	var m corev1.ConfigMap
	err := k.Client.Get(ctx, client.ObjectKey{Namespace: k.EvalNS, Name: resultsName(r)}, &m)
	if apierrors.IsNotFound(err) {
		return "", false, nil
	}
	return m.Data[resultsKey], err == nil, err
}

// releaseAnnotation on a slot's Pod template says whose copy it is.
const releaseAnnotation = "release.bookstore.example/release"

func slotName(slot string) string { return "llm-" + slot }

// Deploy points a slot at the release's file. The slot's Deployment is the
// controller's own, so it takes the fields by force; the route is not.
func (k *Kube) Deploy(ctx context.Context, slot string, r *v1.ModelRelease) error {
	// Half a CPU is reserved, so that an evaluation on the same node cannot
	// starve the copy that serves. A smaller limit reserves all of itself.
	reserve := resource.MustParse("500m")
	if limit, err := resource.ParseQuantity(r.Spec.CPU); err == nil && limit.Cmp(reserve) < 0 {
		reserve = limit
	}
	u := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "apps/v1", "kind": "Deployment",
		"metadata": map[string]any{"name": slotName(slot), "namespace": k.Namespace},
		"spec": map[string]any{"replicas": int64(1), "template": map[string]any{
			"metadata": map[string]any{"annotations": map[string]any{releaseAnnotation: r.Name}},
			"spec": map[string]any{
				"initContainers": []any{map[string]any{"name": "verify",
					"args": []any{"verify", modelFile(r), r.Spec.Model}}},
				"containers": []any{map[string]any{"name": "llama", "image": r.Spec.Image,
					"args": []any{"-m", modelFile(r), "--host", "0.0.0.0", "--port", "8080",
						"-c", "4096", "-np", "4", "-t", "2", "--cache-ram", "0"},
					"resources": map[string]any{"requests": map[string]any{"cpu": reserve.String()},
						"limits": map[string]any{"cpu": r.Spec.CPU}}}},
			},
		}},
	}}
	return k.Client.Apply(ctx, client.ApplyConfigurationFromUnstructured(u),
		client.FieldOwner(Manager), client.ForceOwnership)
}

func (k *Kube) slot(ctx context.Context, slot string) (*appsv1.Deployment, error) {
	var d appsv1.Deployment
	err := k.Client.Get(ctx, client.ObjectKey{Namespace: k.Namespace, Name: slotName(slot)}, &d)
	return &d, err
}

func (k *Kube) Ready(ctx context.Context, slot string) (bool, error) {
	d, err := k.slot(ctx, slot)
	if err != nil {
		return false, err
	}
	s := d.Status
	return d.Spec.Replicas != nil && *d.Spec.Replicas > 0 && s.ObservedGeneration >= d.Generation &&
		s.UpdatedReplicas == *d.Spec.Replicas && s.AvailableReplicas == *d.Spec.Replicas && s.Replicas == *d.Spec.Replicas, nil
}

func (k *Kube) Runs(ctx context.Context, slot string) (string, error) {
	d, err := k.slot(ctx, slot)
	if err != nil {
		return "", err
	}
	return d.Spec.Template.Annotations[releaseAnnotation], nil
}

func (k *Kube) Stop(ctx context.Context, slot string) error {
	d, err := k.slot(ctx, slot)
	if err != nil || d.Spec.Replicas != nil && *d.Spec.Replicas == 0 {
		return err
	}
	old := d.DeepCopy()
	zero := int32(0)
	d.Spec.Replicas = &zero
	return k.Client.Patch(ctx, d, client.MergeFrom(old))
}

// route is the whole of what the controller says about the HTTPRoute. rules is
// an atomic list, so whoever writes a weight owns all of it. Every field the
// API server would default is written out, so an unchanged apply is unchanged.
func (k *Kube) route(name, slot string, percent int) *unstructured.Unstructured {
	backends := []any{}
	for _, s := range []string{Blue, Green} {
		w := percent
		if s != slot {
			w = 100 - percent
		}
		backends = append(backends, map[string]any{
			"group": "", "kind": "Service", "name": slotName(s), "port": int64(8080), "weight": int64(w),
			// The header says which release answered. A filter per backend also
			// makes the gateway count each backend on its own.
			"filters": []any{map[string]any{"type": "ResponseHeaderModifier", "responseHeaderModifier": map[string]any{
				"set": []any{map[string]any{"name": "x-model-slot", "value": s}}}}},
		})
	}
	return &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "gateway.networking.k8s.io/v1", "kind": "HTTPRoute",
		"metadata": map[string]any{"name": name, "namespace": k.Namespace},
		"spec": map[string]any{
			"parentRefs": []any{map[string]any{"group": "gateway.networking.k8s.io", "kind": "Gateway", "name": k.Gateway}},
			"rules": []any{map[string]any{
				"matches":     []any{map[string]any{"path": map[string]any{"type": "PathPrefix", "value": "/"}}},
				"backendRefs": backends,
			}},
		},
	}}
}

// Route is the manifest the route is first created from, under the same field
// manager, so that the first change is not a conflict.
func (k *Kube) Route(name string) ([]byte, error) {
	return json.MarshalIndent(k.route(name, Blue, 100).Object, "", "  ")
}

// Weights applies without force. If a person has changed the rules since, the
// API server refuses with a conflict that names them.
func (k *Kube) Weights(ctx context.Context, route, slot string, percent int) error {
	want := k.route(route, slot, percent)
	live := want.DeepCopy()
	if err := k.Client.Get(ctx, client.ObjectKeyFromObject(want), live); err != nil {
		return err
	}
	if equality.Semantic.DeepEqual(live.Object["spec"], want.Object["spec"]) {
		return nil
	}
	err := k.Client.Apply(ctx, client.ApplyConfigurationFromUnstructured(want), client.FieldOwner(Manager))
	if apierrors.IsConflict(err) {
		return fmt.Errorf("%w: %v", ErrTaken, err)
	}
	return err
}

// Counters reads the gateway proxy's totals for one backend of the route. With
// a filter on each backend the proxy keeps one upstream cluster per backend,
// named after its position in the rule: blue is 0, green is 1.
func (k *Kube) Counters(ctx context.Context, route, slot string, limitMs int) (v1.Counters, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, k.StatsURL, nil)
	if err != nil {
		return v1.Counters{}, err
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return v1.Counters{}, err
	}
	defer res.Body.Close()
	body, err := io.ReadAll(res.Body)
	if err != nil || res.StatusCode != http.StatusOK {
		return v1.Counters{}, fmt.Errorf("gateway stats: %s: %w", res.Status, err)
	}
	index := 0
	if slot == Green {
		index = 1
	}
	return Parse(string(body), fmt.Sprintf("httproute/%s/%s/rule/0/backend/%d", k.Namespace, route, index), limitMs), nil
}

// Parse picks one cluster's totals out of a Prometheus page. A request that
// failed before reaching the backend is in the totals but not the histogram, so
// slow is taken from the histogram alone.
func Parse(page, cluster string, limitMs int) v1.Counters {
	var c v1.Counters
	timed, fast := 0, 0
	for line := range strings.Lines(page) {
		name, rest, ok := strings.Cut(line, "{")
		if !ok || !strings.Contains(rest, `envoy_cluster_name="`+cluster+`"`) {
			continue
		}
		fields := strings.Fields(rest[strings.LastIndex(rest, "}")+1:])
		if len(fields) == 0 {
			continue
		}
		f, err := strconv.ParseFloat(fields[0], 64)
		if err != nil {
			continue
		}
		n := int(f)
		switch {
		case name == "envoy_cluster_upstream_rq_completed":
			c.Total += n
		case name == "envoy_cluster_upstream_rq_xx" && strings.Contains(rest, `envoy_response_code_class="5"`):
			c.Errors += n
		case name == "envoy_cluster_upstream_rq_time_count":
			timed += n
		case name == "envoy_cluster_upstream_rq_time_bucket" && strings.Contains(rest, `le="`+strconv.Itoa(limitMs)+`"`):
			fast += n
		}
	}
	c.Slow = max(timed-fast, 0)
	return c
}
