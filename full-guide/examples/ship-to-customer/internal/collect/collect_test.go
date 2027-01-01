package collect

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/base64"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

const marker = "Zq7-marker-PASSWORD-91xk"

func gz(s string) []byte {
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	_, _ = w.Write([]byte(s))
	_ = w.Close()
	return b.Bytes()
}

// Helm stores a release as base64(gzip(json)) inside a Secret, and kubectl
// prints a Secret's data in base64 again. A plain grep finds nothing there.
func TestCountSeesThroughBase64AndGzip(t *testing.T) {
	inner := base64.StdEncoding.EncodeToString(gz(`{"password":"` + marker + `"}`))
	release := "data:\n  release: " + base64.StdEncoding.EncodeToString([]byte(inner)) + "\n"
	if strings.Contains(release, marker) {
		t.Fatal("the test data is not hidden")
	}
	if n := Count([]byte(release), marker); n != 1 {
		t.Fatalf("release secret: count %d, want 1", n)
	}
	if n := Count([]byte("a="+marker+" b="+base64.StdEncoding.EncodeToString([]byte("user:"+marker))), marker); n != 2 {
		t.Fatalf("plain and base64: count %d, want 2", n)
	}
}

func cluster() *fake.Clientset {
	meta := func(name string) metav1.ObjectMeta {
		return metav1.ObjectMeta{Name: name, Namespace: "shop", Annotations: map[string]string{"note": marker}}
	}
	pod := corev1.PodSpec{Containers: []corev1.Container{{
		Name: "reports", Image: "postgres",
		Env:     []corev1.EnvVar{{Name: "REPORT_DSN", Value: "postgres://u:" + marker + "@db/x"}},
		Command: []string{"sh", "-c", "psql postgres://u:" + marker + "@db/x"},
	}}}
	return fake.NewClientset(
		&appsv1.Deployment{ObjectMeta: meta("reports"), Spec: appsv1.DeploymentSpec{Template: corev1.PodTemplateSpec{Spec: pod}}},
		&corev1.Pod{ObjectMeta: meta("reports-1"), Spec: pod},
		&corev1.Secret{ObjectMeta: meta("db-credentials"), Data: map[string][]byte{"POSTGRES_PASSWORD": []byte(marker)}},
		&corev1.Secret{
			ObjectMeta: metav1.ObjectMeta{Name: "sh.helm.release.v1.shop.v1", Namespace: "shop",
				Labels: map[string]string{"owner": "helm", "name": "shop", "version": "1", "status": "deployed"}},
			Type: "helm.sh/release.v1",
			Data: map[string][]byte{"release": []byte(base64.StdEncoding.EncodeToString(gz(marker)))},
		},
		&corev1.ConfigMap{ObjectMeta: meta("cfg"), Data: map[string]string{"URL": "x://u:" + marker + "@h"}},
		&corev1.Event{ObjectMeta: meta("e1"), Type: "Warning", Reason: "Failed",
			Message: "auth failed with " + marker, InvolvedObject: corev1.ObjectReference{Kind: "Pod", Name: "reports-1"}},
	)
}

// The test that keeps the marker count at zero.
func TestBundleHoldsNoSecret(t *testing.T) {
	logs := func(context.Context, string, string, string, bool) ([]byte, error) {
		return []byte("connecting to postgres://bookstore:" + marker + "@postgres:5432/bookstore\n" +
			"token " + base64.StdEncoding.EncodeToString([]byte(marker)) + "\n" +
			"password=hunter2-not-in-any-secret\n"), nil
	}
	b, err := Collect(context.Background(), cluster(), "shop", logs, Limits{})
	if err != nil {
		t.Fatal(err)
	}
	for name, data := range b.Files {
		if n := Count(data, marker); n != 0 {
			t.Errorf("%s holds the marker %d times:\n%s", name, n, data)
		}
		if bytes.Contains(data, []byte("hunter2")) {
			t.Errorf("%s: a password= value that no Secret holds was not redacted", name)
		}
	}
	for _, want := range []string{"INDEX.md", "workloads.yaml", "events.txt", "secrets.txt", "helm-releases.txt", "logs/reports-1_reports.log"} {
		if _, ok := b.Files[want]; !ok {
			t.Errorf("no %s in the bundle", want)
		}
	}
	if !strings.Contains(string(b.Files["secrets.txt"]), "POSTGRES_PASSWORD") {
		t.Error("the key names of a Secret help diagnosis and must stay")
	}
	if !strings.Contains(string(b.Files["helm-releases.txt"]), "deployed") {
		t.Error("the release status is missing")
	}
}

func TestSizeIsCappedAndSaid(t *testing.T) {
	logs := func(context.Context, string, string, string, bool) ([]byte, error) {
		return bytes.Repeat([]byte("a line of log\n"), 1000), nil
	}
	b, err := Collect(context.Background(), cluster(), "shop", logs, Limits{PerLog: 100, Total: 300})
	if err != nil {
		t.Fatal(err)
	}
	total := 0
	for name, d := range b.Files {
		if name != "INDEX.md" {
			total += len(d)
		}
	}
	if total > 300 {
		t.Fatalf("bundle is %d bytes, cap 300", total)
	}
	if !strings.Contains(string(b.Files["INDEX.md"]), "left out") {
		t.Fatalf("the index does not say what was left out:\n%s", b.Files["INDEX.md"])
	}
}
