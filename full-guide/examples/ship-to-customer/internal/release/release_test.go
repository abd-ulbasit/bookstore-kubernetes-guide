package release

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// The three checks of this file are the release gate: CI runs them and a
// release that fails one is not shipped. They render the real chart with helm,
// so they need helm on PATH and the chart's dependency built.

// dir returns the directory named by the environment variable, so a test can
// be pointed at a changed copy of the chart or the program.
func dir(env, def string) string {
	if v := os.Getenv(env); v != "" {
		return v
	}
	return def
}

var sizes = []string{"small", "medium", "large"}

func render(t *testing.T, size string, extra ...string) []Object {
	t.Helper()
	chart := dir("CHART_DIR", "../../chart")
	args := []string{"template", "shop", chart, "-f", filepath.Join("../../sizes", size+".yaml")}
	cmd := exec.Command("helm", append(args, extra...)...)
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("helm template (size %s): %v", size, err)
	}
	objs, err := Parse(out)
	if err != nil {
		t.Fatal(err)
	}
	return objs
}

// Every supported set of values: each size, with the optional part off and on.
// The list of images in the bundle must be exactly what those renders name.
func TestImageListMatchesEveryRender(t *testing.T) {
	var rendered []string
	for _, size := range sizes {
		for _, reports := range []string{"false", "true"} {
			rendered = append(rendered, Images(render(t, size, "--set", "reports.enabled="+reports))...)
		}
	}
	slices.Sort(rendered)
	rendered = slices.Compact(rendered)

	data, err := os.ReadFile(dir("IMAGES_FILE", "../../images.txt"))
	if err != nil {
		t.Fatal(err)
	}
	list, err := ParseList(string(data))
	if err != nil {
		t.Fatal(err)
	}
	var listed []string
	for _, e := range list {
		listed = append(listed, Normalize(e.Source))
	}
	for _, img := range rendered {
		if !slices.Contains(listed, img) {
			t.Errorf("the chart renders %s and the list does not have it", img)
		}
	}
	for _, img := range listed {
		if !slices.Contains(rendered, img) {
			t.Errorf("the list has %s and no supported render uses it", img)
		}
	}
}

// No Pod of any release runs as the namespace's default ServiceAccount. The
// upgrade gate renders only when a release names the change it builds on.
func TestEveryPodNamesItsServiceAccount(t *testing.T) {
	gated := t.TempDir()
	if err := os.CopyFS(gated, os.DirFS(dir("CHART_DIR", "../../chart"))); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(gated, "files"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(gated, "files", "requires"), []byte("002\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("CHART_DIR", gated)
	seen := map[string]bool{}
	for _, size := range sizes {
		for _, o := range render(t, size, "--set", "reports.enabled=true") {
			if o.Pod == nil {
				continue
			}
			seen[o.Name] = true
			if n := o.Pod.ServiceAccountName; n == "" || n == "default" {
				t.Errorf("size %s: %s %s runs as the default ServiceAccount", size, o.Kind, o.Name)
			}
		}
	}
	for _, name := range []string{"reports", "product-migrate", "product-upgrade-gate", "product-smoke"} {
		if !seen[name] {
			t.Errorf("%s was not rendered, so it was not checked", name)
		}
	}
}

// The stated minimum of a size is what preflight compares with the customer's
// cluster, so it must be the sum the chart really asks for.
func TestStatedMinimumMatchesRender(t *testing.T) {
	for _, size := range sizes {
		stated, err := ReadSize(filepath.Join("../../sizes", size+".yaml"))
		if err != nil {
			t.Fatal(err)
		}
		got := Minimum(render(t, size, "--set", "reports.enabled=true"))
		t.Logf("size %-6s renders to cpu=%s memory=%s", size, got.CPU.String(), got.Memory.String())
		if got.CPU.Cmp(stated.CPU) != 0 || got.Memory.Cmp(stated.Memory) != 0 {
			t.Errorf("size %s states cpu=%s memory=%s but renders to cpu=%s memory=%s",
				size, stated.CPU.String(), stated.Memory.String(), got.CPU.String(), got.Memory.String())
		}
	}
}

// A setting the program reads and the chart never sets is a setting the
// customer cannot change, or a default nobody chose for them.
func TestChartSetsEverySettingTheProgramReads(t *testing.T) {
	objs := render(t, "small")
	for _, app := range []string{"catalog", "orders", "payments-worker"} {
		read, err := SettingsRead(filepath.Join(dir("APP_DIR", "../../../bookstore/app"), app))
		if err != nil {
			t.Fatal(err)
		}
		if len(read) == 0 {
			t.Fatalf("%s: found no setting in the source; the check would pass by accident", app)
		}
		set := SettingsSet(objs, app)
		for _, name := range read {
			if !slices.Contains(set, name) {
				t.Errorf("%s reads %s and the chart does not set it", app, name)
			}
		}
		t.Logf("%-15s reads %s", app, strings.Join(read, " "))
	}
}

func TestSettingsReadFindsBothForms(t *testing.T) {
	d := t.TempDir()
	src := `package main
import "os"
func main() { _ = os.Getenv("A"); _, _ = os.LookupEnv("B"); _ = env("C", "1") }
func env(k, d string) string { return os.Getenv(k) + d }`
	if err := os.WriteFile(filepath.Join(d, "main.go"), []byte(src), 0o600); err != nil {
		t.Fatal(err)
	}
	got, err := SettingsRead(d)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"A", "B", "C"}; !slices.Equal(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

// The init containers are pulled too, so they belong in the list.
func TestImagesIncludesInitContainers(t *testing.T) {
	objs, err := Parse([]byte(`
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  template:
    spec:
      initContainers: [{name: init, image: only-init}]
      containers: [{name: web, image: web}]
`))
	if err != nil {
		t.Fatal(err)
	}
	if got, want := Images(objs), []string{"only-init", "web"}; !slices.Equal(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestNormalize(t *testing.T) {
	for in, want := range map[string]string{
		"docker.io/library/redis@sha256:ab": "redis@sha256:ab",
		"redis@sha256:ab":                   "redis@sha256:ab",
		"bookstore/catalog:1.0":             "bookstore/catalog:1.0",
	} {
		if got := Normalize(in); got != want {
			t.Errorf("Normalize(%q) = %q, want %q", in, got, want)
		}
	}
}
