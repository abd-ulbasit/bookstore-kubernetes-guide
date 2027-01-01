// Package release reads what the product's chart renders: the images, the
// requests and the settings. The release checks and preflight both use it, so
// they cannot disagree about what the product needs.
package release

import (
	"bytes"
	"errors"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/util/yaml"
	sigsyaml "sigs.k8s.io/yaml"
)

// Object is one rendered manifest. Pod is set when the object makes Pods.
type Object struct {
	APIVersion, Kind, Name string
	Replicas               int64
	Labels                 map[string]string
	Pod                    *corev1.PodSpec
	Data                   map[string]string // ConfigMap data
	Claims                 []string          // StatefulSet volume claim templates
	ClaimClasses           []*string         // each claim's storageClassName; nil when unset
}

// Parse splits rendered YAML into objects.
func Parse(manifest []byte) ([]Object, error) {
	d := yaml.NewYAMLOrJSONDecoder(bytes.NewReader(manifest), 4096)
	var objs []Object
	for {
		var u unstructured.Unstructured
		if err := d.Decode(&u.Object); errors.Is(err, io.EOF) {
			return objs, nil
		} else if err != nil {
			return nil, fmt.Errorf("parse manifest: %w", err)
		}
		if u.Object == nil {
			continue
		}
		o := Object{APIVersion: u.GetAPIVersion(), Kind: u.GetKind(), Name: u.GetName(), Replicas: 1}
		if n, ok, _ := unstructured.NestedInt64(u.Object, "spec", "replicas"); ok {
			o.Replicas = n
		} else if f, ok, _ := unstructured.NestedFloat64(u.Object, "spec", "replicas"); ok {
			o.Replicas = int64(f)
		}
		if o.Kind == "ConfigMap" {
			o.Data, _, _ = unstructured.NestedStringMap(u.Object, "data")
		}
		claims, _, _ := unstructured.NestedSlice(u.Object, "spec", "volumeClaimTemplates")
		for _, c := range claims {
			if m, ok := c.(map[string]any); ok {
				name, _, _ := unstructured.NestedString(m, "metadata", "name")
				o.Claims = append(o.Claims, name)
				var class *string
				if v, ok, _ := unstructured.NestedString(m, "spec", "storageClassName"); ok {
					class = &v
				}
				o.ClaimClasses = append(o.ClaimClasses, class)
			}
		}
		var path []string
		switch o.Kind {
		case "Deployment", "StatefulSet", "Job", "DaemonSet":
			path = []string{"spec", "template"}
		case "CronJob":
			path = []string{"spec", "jobTemplate", "spec", "template"}
		}
		if path != nil {
			m, ok, err := unstructured.NestedMap(u.Object, path...)
			if !ok || err != nil {
				return nil, fmt.Errorf("%s %s has no pod template", o.Kind, o.Name)
			}
			var t corev1.PodTemplateSpec
			if err := runtime.DefaultUnstructuredConverter.FromUnstructured(m, &t); err != nil {
				return nil, fmt.Errorf("%s %s: %w", o.Kind, o.Name, err)
			}
			o.Pod, o.Labels = &t.Spec, t.Labels
		}
		objs = append(objs, o)
	}
}

// Images returns every image any Pod of the objects would pull, including
// init containers, which a list written by hand tends to forget.
func Images(objs []Object) []string {
	var out []string
	for _, o := range objs {
		if o.Pod == nil {
			continue
		}
		for _, c := range slices.Concat(o.Pod.InitContainers, o.Pod.Containers) {
			out = append(out, Normalize(c.Image))
		}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

// Normalize drops the default registry, so the same image written two ways
// compares equal.
func Normalize(image string) string {
	return strings.TrimPrefix(strings.TrimPrefix(image, "docker.io/"), "library/")
}

// Entry is one line of images.txt: the name in the bundle, where the vendor
// copies it from, and the chart values that must point at the copy.
type Entry struct {
	Name, Source string
	Keys         []string
}

// ParseList reads images.txt.
func ParseList(text string) ([]Entry, error) {
	var out []Entry
	for line := range strings.Lines(text) {
		f := strings.Fields(line)
		if len(f) == 0 || strings.HasPrefix(f[0], "#") {
			continue
		}
		if len(f) != 3 {
			return nil, fmt.Errorf("want NAME SOURCE KEYS, got %q", strings.TrimSpace(line))
		}
		out = append(out, Entry{f[0], f[1], strings.Split(f[2], ",")})
	}
	return out, nil
}

// Totals is an amount of CPU and memory requests.
type Totals struct {
	CPU    resource.Quantity `json:"cpu"`
	Memory resource.Quantity `json:"memory"`
}

func (t *Totals) add(o Totals, times int64) {
	for range times {
		t.CPU.Add(o.CPU)
		t.Memory.Add(o.Memory)
	}
}

// PodRequests sums the requests of a Pod's containers. The product has no
// init container with a request larger than that sum.
func PodRequests(p *corev1.PodSpec) Totals {
	var t Totals
	for _, c := range p.Containers {
		t.add(Totals{*c.Resources.Requests.Cpu(), *c.Resources.Requests.Memory()}, 1)
	}
	return t
}

// Minimum is the room a size needs: every replica, one extra Pod of each
// Deployment for the rolling update, and the largest Job running beside them.
func Minimum(objs []Object) Totals {
	var sum, job Totals
	for _, o := range objs {
		if o.Pod == nil {
			continue
		}
		r := PodRequests(o.Pod)
		switch o.Kind {
		case "Deployment":
			sum.add(r, o.Replicas+1)
		case "StatefulSet":
			sum.add(r, o.Replicas)
		case "Job", "CronJob":
			if r.Memory.Cmp(job.Memory) > 0 {
				job.Memory = r.Memory
			}
			if r.CPU.Cmp(job.CPU) > 0 {
				job.CPU = r.CPU
			}
		}
	}
	sum.add(job, 1)
	return sum
}

// ReadSize returns the minimum a size file states under size.minimum.
func ReadSize(path string) (Totals, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return Totals{}, err
	}
	var f struct {
		Size struct {
			Minimum Totals `json:"minimum"`
		} `json:"size"`
	}
	if err := sigsyaml.Unmarshal(data, &f); err != nil {
		return Totals{}, fmt.Errorf("%s: %w", path, err)
	}
	if f.Size.Minimum.Memory.IsZero() {
		return Totals{}, fmt.Errorf("%s states no size.minimum", path)
	}
	return f.Size.Minimum, nil
}

// SettingsRead lists the environment variables the Go source in dir asks for:
// a string literal given to os.Getenv, os.LookupEnv or the env helper. A name
// built at run time is not found, so the program must not build names.
func SettingsRead(dir string) ([]string, error) {
	files, err := filepath.Glob(filepath.Join(dir, "*.go"))
	if err != nil {
		return nil, err
	}
	var out []string
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		tree, err := parser.ParseFile(token.NewFileSet(), f, nil, 0)
		if err != nil {
			return nil, err
		}
		ast.Inspect(tree, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok || len(call.Args) == 0 {
				return true
			}
			var name string
			switch fn := call.Fun.(type) {
			case *ast.Ident:
				name = fn.Name
			case *ast.SelectorExpr:
				name = fmt.Sprintf("%s.%s", fn.X, fn.Sel.Name)
			}
			if lit, ok := call.Args[0].(*ast.BasicLit); ok && slices.Contains([]string{"env", "os.Getenv", "os.LookupEnv"}, name) {
				if v, err := strconv.Unquote(lit.Value); err == nil {
					out = append(out, v)
				}
			}
			return true
		})
	}
	slices.Sort(out)
	return slices.Compact(out), nil
}

// SettingsSet lists the environment variables the chart gives the Deployment.
func SettingsSet(objs []Object, deployment string) []string {
	var out []string
	for _, o := range objs {
		if o.Kind != "Deployment" || o.Name != deployment {
			continue
		}
		for _, c := range o.Pod.Containers {
			for _, e := range c.Env {
				out = append(out, e.Name)
			}
			for _, from := range c.EnvFrom {
				for _, m := range objs {
					if from.ConfigMapRef != nil && m.Kind == "ConfigMap" && m.Name == from.ConfigMapRef.Name {
						for k := range m.Data {
							out = append(out, k)
						}
					}
				}
			}
		}
	}
	return out
}
