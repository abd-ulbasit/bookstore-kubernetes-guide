// Package preflight answers, before an install, whether it can work. It uses
// the installer's own rights and changes nothing: it reads, asks the API
// server what the caller may do, and sends dry runs.
package preflight

import (
	"context"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"time"

	authv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/version"
	"k8s.io/client-go/kubernetes"

	"bookstore.example/ship-to-customer/internal/release"
)

// Ref is an image the bundle carries, as the customer's registry names it.
type Ref struct{ Repository, Digest string }

// Input is what the vendor knows about a release and where it goes.
type Input struct {
	Namespace              string
	Objects                []release.Object // the release as it will be rendered
	Need                   release.Totals   // the size's stated minimum
	MinVersion, MaxVersion string           // supported minor versions, "1.35"
	Registry               string           // base URL, as seen from here
	Images                 []Ref
}

// Result is one check. Fix says what to do and is set when OK is false.
type Result struct {
	Check, Detail, Fix string
	OK                 bool
}

// Run does every check, also after one fails: a customer who is told about
// one problem a day stops answering.
func Run(ctx context.Context, c kubernetes.Interface, in Input) []Result {
	checks := []struct {
		name string
		run  func(context.Context, kubernetes.Interface, Input) (string, string, error)
	}{
		{"version", checkVersion},
		{"storageclass", checkStorageClass},
		{"room", checkRoom},
		{"rights", checkRights},
		{"registry", checkRegistry},
		{"admission", checkAdmission},
	}
	var out []Result
	for _, k := range checks {
		detail, fix, err := k.run(ctx, c, in)
		if err != nil {
			// A check that could not run is not a pass.
			detail, fix = "could not check: "+err.Error(), "give the installer the read right named in the error, or check this by hand"
		}
		out = append(out, Result{Check: k.name, Detail: detail, Fix: fix, OK: fix == ""})
	}
	return out
}

func checkVersion(_ context.Context, c kubernetes.Interface, in Input) (string, string, error) {
	info, err := c.Discovery().ServerVersion()
	if err != nil {
		return "", "", err
	}
	v, err := version.ParseGeneric(info.GitVersion)
	if err != nil {
		return "", "", err
	}
	lo, hi := version.MustParseGeneric(in.MinVersion), version.MustParseGeneric(in.MaxVersion)
	detail := fmt.Sprintf("server %s, supported %s to %s", info.GitVersion, in.MinVersion, in.MaxVersion)
	if minor := version.MajorMinor(v.Major(), v.Minor()); minor.LessThan(lo) || hi.LessThan(minor) {
		return detail, "upgrade the cluster into the range, or ask the vendor for a release that supports it", nil
	}
	return detail, "", nil
}

func checkStorageClass(ctx context.Context, c kubernetes.Interface, in Input) (string, string, error) {
	list, err := c.StorageV1().StorageClasses().List(ctx, metav1.ListOptions{})
	if err != nil {
		return "", "", err
	}
	var have []string
	def := ""
	for _, s := range list.Items {
		have = append(have, s.Name)
		if def == "" && s.Annotations["storageclass.kubernetes.io/is-default-class"] == "true" {
			def = s.Name
		}
	}
	// A claim with no class needs a default. A named class has to exist. An
	// empty name asks for no class at all.
	needDefault := false
	var named []string
	for _, o := range in.Objects {
		for _, class := range o.ClaimClasses {
			switch {
			case class == nil:
				needDefault = true
			case *class != "":
				named = append(named, *class)
			}
		}
	}
	for _, name := range named {
		if !slices.Contains(have, name) {
			return "no StorageClass named " + name + ", so the database volume would stay Pending",
				"create it, or set bookstore.postgres.persistence.storageClassName to one that exists", nil
		}
	}
	switch {
	case needDefault && def == "":
		return "no default StorageClass, so the database volume would stay Pending",
			"mark one StorageClass default, or set bookstore.postgres.persistence.storageClassName", nil
	case needDefault:
		return "default StorageClass " + def, "", nil
	}
	return "no volume claim needs a default StorageClass, and each named class exists", "", nil
}

// checkRoom compares the stated minimum with what the nodes can allocate and
// with what is left of the namespace's quotas. It does not see what other
// namespaces already use: listing every Pod of the cluster is more right than
// a customer should give an installer.
func checkRoom(ctx context.Context, c kubernetes.Interface, in Input) (string, string, error) {
	nodes, err := c.CoreV1().Nodes().List(ctx, metav1.ListOptions{})
	if err != nil {
		return "", "", err
	}
	var free release.Totals
	for _, n := range nodes.Items {
		if n.Spec.Unschedulable || slices.ContainsFunc(n.Spec.Taints, func(t corev1.Taint) bool { return t.Effect != corev1.TaintEffectPreferNoSchedule }) {
			continue
		}
		free.CPU.Add(*n.Status.Allocatable.Cpu())
		free.Memory.Add(*n.Status.Allocatable.Memory())
	}
	need := fmt.Sprintf("need cpu=%s memory=%s", in.Need.CPU.String(), in.Need.Memory.String())
	var short []string
	if free.CPU.Cmp(in.Need.CPU) < 0 || free.Memory.Cmp(in.Need.Memory) < 0 {
		short = append(short, fmt.Sprintf("schedulable nodes allocate cpu=%s memory=%s", free.CPU.String(), free.Memory.String()))
	}
	quotas, err := c.CoreV1().ResourceQuotas(in.Namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return "", "", err
	}
	for _, q := range quotas.Items {
		// "cpu" and "memory" in a quota mean the same as the requests. names.
		for name, want := range map[corev1.ResourceName]string{"requests.cpu": "cpu", "requests.memory": "memory", "cpu": "cpu", "memory": "memory"} {
			hard, ok := q.Status.Hard[name]
			if !ok {
				continue
			}
			left := hard.DeepCopy()
			left.Sub(q.Status.Used[name])
			n := in.Need.CPU
			if want == "memory" {
				n = in.Need.Memory
			}
			if left.Cmp(n) < 0 {
				short = append(short, fmt.Sprintf("quota %s has %s %s left", q.Name, left.String(), name))
			}
		}
	}
	if len(short) > 0 {
		slices.Sort(short)
		return need + "; " + strings.Join(short, "; "), "raise the quota or add nodes, or choose a smaller size", nil
	}
	return need + ", and the nodes and quotas have it", "", nil
}

// resources maps the kinds the product renders to their resource names. An
// unknown kind fails the check, so a new kind in the chart cannot slip past.
var resources = map[string]string{
	"ConfigMap": "configmaps", "Secret": "secrets", "Service": "services", "ServiceAccount": "serviceaccounts",
	"Deployment": "deployments", "StatefulSet": "statefulsets", "Job": "jobs", "CronJob": "cronjobs",
	"NetworkPolicy": "networkpolicies",
}

// checkRights asks about the kinds the release renders, plus what Helm needs to
// store its release (a Secret) and to wait (ReplicaSets of a Deployment, a
// watch on hook Jobs). The dry run of admission creates Pods.
func checkRights(ctx context.Context, c kubernetes.Interface, in Input) (string, string, error) {
	need := map[string]string{"secrets": "", "pods": ""}
	for _, o := range in.Objects {
		r, ok := resources[o.Kind]
		if !ok {
			return "", "", fmt.Errorf("the release renders a %s, which preflight does not know", o.Kind)
		}
		group, _, found := strings.Cut(o.APIVersion, "/")
		if !found {
			group = ""
		}
		need[r] = group
		if o.Kind == "Deployment" {
			need["replicasets"] = "apps"
		}
	}
	var missing []string
	for res, group := range need {
		verbs := []string{"create", "get", "list", "patch", "update", "delete"}
		switch res {
		case "pods":
			verbs = []string{"create", "get", "list", "watch"}
		case "replicasets":
			verbs = []string{"get", "list"}
		case "jobs":
			verbs = append(verbs, "watch")
		}
		var no []string
		for _, verb := range verbs {
			r, err := c.AuthorizationV1().SelfSubjectAccessReviews().Create(ctx, &authv1.SelfSubjectAccessReview{
				Spec: authv1.SelfSubjectAccessReviewSpec{ResourceAttributes: &authv1.ResourceAttributes{
					Namespace: in.Namespace, Verb: verb, Group: group, Resource: res}},
			}, metav1.CreateOptions{})
			if err != nil {
				return "", "", err
			}
			if !r.Status.Allowed {
				no = append(no, verb)
			}
		}
		if len(no) > 0 {
			missing = append(missing, fmt.Sprintf("%s: %s", res, strings.Join(no, ",")))
		}
	}
	slices.Sort(missing)
	if len(missing) > 0 {
		return "the installer may not " + strings.Join(missing, "; "),
			"ask a cluster administrator to add these to the installer's Role", nil
	}
	return fmt.Sprintf("the installer has the rights for %d resource types in %s", len(need), in.Namespace), "", nil
}

// checkRegistry proves that every digest of the bundle was loaded. It runs
// from the operator's machine: it does not prove that a node reaches the
// registry.
func checkRegistry(ctx context.Context, _ kubernetes.Interface, in Input) (string, string, error) {
	client := &http.Client{Timeout: 10 * time.Second}
	var missing []string
	login := 0
	for _, img := range in.Images {
		req, err := http.NewRequestWithContext(ctx, http.MethodHead, fmt.Sprintf("%s/v2/%s/manifests/%s", in.Registry, img.Repository, img.Digest), nil)
		if err != nil {
			return "", "", err
		}
		req.Header.Set("Accept", "application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, "+
			"application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json")
		res, err := client.Do(req)
		if err != nil {
			return "the registry does not answer: " + err.Error(), "check the registry address and that it is running", nil
		}
		res.Body.Close()
		switch res.StatusCode {
		case http.StatusOK:
		case http.StatusUnauthorized, http.StatusForbidden:
			login = res.StatusCode
		default:
			missing = append(missing, fmt.Sprintf("%s (HTTP %d)", img.Repository, res.StatusCode))
		}
	}
	if login != 0 {
		return fmt.Sprintf("the registry asks for a login (HTTP %d), which this check does not send", login),
			"check by hand with oras resolve", nil
	}
	if len(missing) > 0 {
		return "not in the registry: " + strings.Join(missing, ", "), "load the bundle into the registry again", nil
	}
	return fmt.Sprintf("the registry has all %d images by digest", len(in.Images)), "", nil
}

// checkAdmission sends each workload's Pod as a server dry run, so the
// cluster's own admission (Pod Security, quota, policies, webhooks) answers
// for the real Pod without storing it.
func checkAdmission(ctx context.Context, c kubernetes.Interface, in Input) (string, string, error) {
	var refused []string
	n := 0
	for _, o := range in.Objects {
		if o.Pod == nil {
			continue
		}
		n++
		pod := &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{GenerateName: "preflight-" + o.Name + "-", Namespace: in.Namespace, Labels: o.Labels},
			Spec:       *o.Pod.DeepCopy(),
		}
		// ServiceAccounts of the release do not exist before the install, and
		// the ServiceAccount admission plugin would refuse the Pod for that.
		pod.Spec.ServiceAccountName = ""
		// A StatefulSet's claimed volumes are added by its controller.
		for _, claim := range o.Claims {
			pod.Spec.Volumes = append(pod.Spec.Volumes, corev1.Volume{Name: claim, VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}})
		}
		if _, err := c.CoreV1().Pods(in.Namespace).Create(ctx, pod, metav1.CreateOptions{DryRun: []string{metav1.DryRunAll}}); err != nil {
			refused = append(refused, fmt.Sprintf("%s: %v", o.Name, err))
		}
	}
	if len(refused) > 0 {
		return "admission refuses " + strings.Join(refused, "; "), "fix what the message names: a namespace label, a PriorityClass, a quota or a policy", nil
	}
	return fmt.Sprintf("admission accepts the Pods of all %d workloads (server dry run)", n), "", nil
}
