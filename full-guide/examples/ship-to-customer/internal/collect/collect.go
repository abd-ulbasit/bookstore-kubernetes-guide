// Package collect builds a support bundle: a fixed list of things from one
// namespace, with values dropped, secrets redacted, a size cap and an index
// the customer reads before sending it.
package collect

import (
	"context"
	"fmt"
	"slices"
	"strings"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"sigs.k8s.io/yaml"
)

// Logs reads one container's log. previous asks for the run before a restart.
type Logs func(ctx context.Context, namespace, pod, container string, previous bool) ([]byte, error)

// Limits caps the bundle. Zero means the default.
type Limits struct{ PerLog, Total int }

// Bundle is the files of a support bundle, by name.
type Bundle struct{ Files map[string][]byte }

// Collect reads only what it lists here. Nothing is collected "by default",
// so a new kind of object in the product is not sent until someone adds it.
func Collect(ctx context.Context, c kubernetes.Interface, ns string, logs Logs, lim Limits) (*Bundle, error) {
	if lim.PerLog == 0 {
		lim.PerLog = 64 << 10
	}
	if lim.Total == 0 {
		lim.Total = 4 << 20
	}
	all := metav1.ListOptions{}
	// Secrets are read so that their values can be removed from everything
	// else. Their values are never written.
	secrets, err := c.CoreV1().Secrets(ns).List(ctx, all)
	if err != nil {
		return nil, fmt.Errorf("list secrets (needed to redact their values): %w", err)
	}
	red := newRedactor(secrets.Items)
	w := &writer{files: map[string][]byte{}, left: lim.Total, red: red}

	var sec, rel []string
	for _, s := range secrets.Items {
		if s.Labels["owner"] == "helm" {
			// Status only. The release data holds every value of the install.
			rel = append(rel, fmt.Sprintf("release=%s revision=%s status=%s", s.Labels["name"], s.Labels["version"], s.Labels["status"]))
			continue
		}
		sec = append(sec, fmt.Sprintf("%s type=%s keys=%s", s.Name, s.Type, strings.Join(keys(s.Data), ",")))
	}

	if v, err := c.Discovery().ServerVersion(); err == nil {
		w.add("version.txt", []string{v.GitVersion})
	} else {
		w.note("version.txt", "not collected: "+err.Error())
	}
	if nodes, err := c.CoreV1().Nodes().List(ctx, all); err == nil {
		var l []string
		for _, n := range nodes.Items {
			l = append(l, fmt.Sprintf("%s kubelet=%s allocatable cpu=%s memory=%s%s", n.Name, n.Status.NodeInfo.KubeletVersion,
				n.Status.Allocatable.Cpu(), n.Status.Allocatable.Memory(), conditions(n.Status.Conditions)))
		}
		w.add("nodes.txt", l)
	} else {
		w.note("nodes.txt", "not collected: "+err.Error())
	}
	if scs, err := c.StorageV1().StorageClasses().List(ctx, all); err == nil {
		var l []string
		for _, s := range scs.Items {
			l = append(l, fmt.Sprintf("%s provisioner=%s default=%t", s.Name, s.Provisioner,
				s.Annotations["storageclass.kubernetes.io/is-default-class"] == "true"))
		}
		w.add("storageclasses.txt", l)
	} else {
		w.note("storageclasses.txt", "not collected: "+err.Error())
	}

	// The small files that answer most questions go first, logs last, so the
	// size cap costs logs and not the events.
	events, err := c.CoreV1().Events(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	var ev []string
	for _, e := range events.Items {
		ev = append(ev, fmt.Sprintf("%s %s %s/%s x%d: %s", e.Type, e.Reason, e.InvolvedObject.Kind, e.InvolvedObject.Name, max(e.Count, 1), e.Message))
	}
	slices.Sort(ev)
	w.add("events.txt", ev)
	w.add("secrets.txt", sec)
	w.add("helm-releases.txt", rel)

	cms, err := c.CoreV1().ConfigMaps(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	var cm []string
	for _, m := range cms.Items {
		cm = append(cm, m.Name+" keys="+strings.Join(keys(m.Data), ",")) // names, not values
	}
	w.add("configmaps.txt", cm)
	quotas, err := c.CoreV1().ResourceQuotas(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	var q []string
	for _, r := range quotas.Items {
		for name, hard := range r.Status.Hard {
			used := r.Status.Used[name]
			q = append(q, fmt.Sprintf("%s %s used=%s hard=%s", r.Name, name, used.String(), hard.String()))
		}
	}
	slices.Sort(q)
	w.add("quotas.txt", q)
	pvcs, err := c.CoreV1().PersistentVolumeClaims(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	var pv []string
	for _, p := range pvcs.Items {
		pv = append(pv, fmt.Sprintf("%s phase=%s", p.Name, p.Status.Phase))
	}
	w.add("volumeclaims.txt", pv)

	workloads, err := workloads(ctx, c, ns)
	if err != nil {
		return nil, err
	}
	w.addBytes("workloads.yaml", workloads)
	policies, err := c.NetworkingV1().NetworkPolicies(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	var np []byte
	for _, p := range policies.Items {
		b, err := yaml.Marshal(map[string]any{"name": p.Name, "spec": p.Spec})
		if err != nil {
			return nil, err
		}
		np = append(append(np, "---\n"...), b...)
	}
	w.addBytes("networkpolicies.yaml", np)

	pods, err := c.CoreV1().Pods(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	var status []string
	for _, p := range pods.Items {
		line := fmt.Sprintf("%s phase=%s%s", p.Name, p.Status.Phase, podConditions(p.Status.Conditions))
		for _, s := range slices.Concat(p.Status.InitContainerStatuses, p.Status.ContainerStatuses) {
			line += fmt.Sprintf("\n  %s ready=%t restarts=%d%s", s.Name, s.Ready, s.RestartCount, state(s.State))
		}
		status = append(status, line)
	}
	w.add("pods.txt", status)
	for _, p := range pods.Items {
		for _, ct := range slices.Concat(p.Spec.InitContainers, p.Spec.Containers) {
			name := "logs/" + p.Name + "_" + ct.Name + ".log"
			data, err := logs(ctx, ns, p.Name, ct.Name, false)
			if err != nil {
				w.note(name, "no log: "+err.Error())
				continue
			}
			// Redact before cutting: a cut through the middle of a secret
			// would leave half of it that no longer matches.
			data, n := red.redact(data)
			if len(data) > lim.PerLog {
				data = data[len(data)-lim.PerLog:]
			}
			w.put(name, data, n)
			// The run that crashed often says why; the current one is too young.
			if restarted(p.Status, ct.Name) {
				prev := strings.TrimSuffix(name, ".log") + ".previous.log"
				if data, err := logs(ctx, ns, p.Name, ct.Name, true); err == nil {
					data, n := red.redact(data)
					w.put(prev, data[max(0, len(data)-lim.PerLog):], n)
				}
			}
		}
	}
	w.index()
	return &Bundle{Files: w.files}, nil
}

// dropHandler hides what a probe or a lifecycle hook runs or sends.
func dropHandler(exec *corev1.ExecAction, get *corev1.HTTPGetAction) {
	if exec != nil {
		exec.Command = []string{"(dropped)"}
	}
	if get != nil {
		for i := range get.HTTPHeaders {
			get.HTTPHeaders[i].Value = "(dropped)"
		}
	}
}

// workloads writes the specs without the places where values hide: env
// values, commands, arguments, probe and hook commands and headers, and
// annotations. Names and references stay.
func workloads(ctx context.Context, c kubernetes.Interface, ns string) ([]byte, error) {
	var out []byte
	add := func(kind, name string, replicas any, spec corev1.PodSpec, status any, more ...any) error {
		for _, list := range [][]corev1.Container{spec.InitContainers, spec.Containers} {
			for i := range list {
				list[i].Command, list[i].Args = nil, nil
				for _, p := range []*corev1.Probe{list[i].ReadinessProbe, list[i].LivenessProbe, list[i].StartupProbe} {
					if p != nil {
						dropHandler(p.Exec, p.HTTPGet)
					}
				}
				if l := list[i].Lifecycle; l != nil {
					for _, h := range []*corev1.LifecycleHandler{l.PostStart, l.PreStop} {
						if h != nil {
							dropHandler(h.Exec, h.HTTPGet)
						}
					}
				}
				for j := range list[i].Env {
					if list[i].Env[j].Value != "" {
						list[i].Env[j].Value = "(dropped)"
					}
				}
			}
		}
		doc := map[string]any{"kind": kind, "name": name, "replicas": replicas, "status": status,
			"containers": spec.Containers, "initContainers": spec.InitContainers}
		for i := 0; i+1 < len(more); i += 2 {
			doc[more[i].(string)] = more[i+1]
		}
		b, err := yaml.Marshal(doc)
		out = append(append(out, "---\n"...), b...)
		return err
	}
	all := metav1.ListOptions{}
	deps, err := c.AppsV1().Deployments(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	for _, d := range deps.Items {
		if err := add("Deployment", d.Name, d.Spec.Replicas, *d.Spec.Template.Spec.DeepCopy(), d.Status); err != nil {
			return nil, err
		}
	}
	sets, err := c.AppsV1().StatefulSets(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	for _, s := range sets.Items {
		if err := add("StatefulSet", s.Name, s.Spec.Replicas, *s.Spec.Template.Spec.DeepCopy(), s.Status); err != nil {
			return nil, err
		}
	}
	jobs, err := c.BatchV1().Jobs(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	for _, j := range jobs.Items {
		if err := add("Job", j.Name, j.Spec.Completions, *j.Spec.Template.Spec.DeepCopy(), j.Status); err != nil {
			return nil, err
		}
	}
	crons, err := c.BatchV1().CronJobs(ns).List(ctx, all)
	if err != nil {
		return nil, err
	}
	for _, cj := range crons.Items {
		if err := add("CronJob", cj.Name, nil, *cj.Spec.JobTemplate.Spec.Template.Spec.DeepCopy(), cj.Status,
			"schedule", cj.Spec.Schedule, "suspend", cj.Spec.Suspend); err != nil {
			return nil, err
		}
	}
	return out, nil
}

type writer struct {
	files map[string][]byte
	idx   []string
	left  int
	red   *redactor
}

func (w *writer) add(name string, lines []string) {
	var b []byte
	for _, l := range lines {
		b = append(append(b, l...), '\n')
	}
	w.addBytes(name, b)
}

func (w *writer) addBytes(name string, data []byte) {
	data, n := w.red.redact(data)
	w.put(name, data, n)
}

// put stores data that has already been redacted.
func (w *writer) put(name string, data []byte, redacted int) {
	if len(data) > w.left {
		w.note(name, fmt.Sprintf("left out: %d bytes would pass the size cap", len(data)))
		return
	}
	w.left -= len(data)
	w.files[name] = data
	w.idx = append(w.idx, fmt.Sprintf("| %s | %d | %d |", name, len(data), redacted))
}

func (w *writer) note(name, why string) {
	clean, n := w.red.redact([]byte(why))
	w.idx = append(w.idx, fmt.Sprintf("| %s | %s | %d |", name, clean, n))
}

func (w *writer) index() {
	w.files["INDEX.md"] = []byte("# Support bundle: read this before you send it\n\n" +
		"Taken from one namespace. No Secret value, ConfigMap value, command line,\n" +
		"probe header or literal environment value is written. Text that matched a\n" +
		"known secret or a password pattern reads REDACTED. Redaction by pattern can\n" +
		"miss things: open the logs.\n\n| file | bytes | redactions |\n|---|---|---|\n" + strings.Join(w.idx, "\n") + "\n")
}

func keys[V any](m map[string]V) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	slices.Sort(out)
	return out
}

func conditions(cs []corev1.NodeCondition) (s string) {
	for _, c := range cs {
		s += fmt.Sprintf(" %s=%s", c.Type, c.Status)
	}
	return s
}

func restarted(s corev1.PodStatus, container string) bool {
	return slices.ContainsFunc(slices.Concat(s.InitContainerStatuses, s.ContainerStatuses), func(c corev1.ContainerStatus) bool {
		return c.Name == container && c.RestartCount > 0
	})
}

func podConditions(cs []corev1.PodCondition) (s string) {
	for _, c := range cs {
		if c.Status != corev1.ConditionTrue {
			s += fmt.Sprintf(" %s=%s(%s: %s)", c.Type, c.Status, c.Reason, c.Message)
		}
	}
	return s
}

func state(s corev1.ContainerState) string {
	switch {
	case s.Waiting != nil:
		return fmt.Sprintf(" waiting=%s %s", s.Waiting.Reason, s.Waiting.Message)
	case s.Terminated != nil:
		return fmt.Sprintf(" terminated=%s exit=%d", s.Terminated.Reason, s.Terminated.ExitCode)
	}
	return " running"
}
