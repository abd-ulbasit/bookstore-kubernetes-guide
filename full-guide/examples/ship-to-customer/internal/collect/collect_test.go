package collect

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/base64"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

const marker = "Zq7-marker-PASSWORD-91xk"

// plain is in no Secret, so the redactor cannot learn it: only dropping the
// places where it sits keeps it out.
const plain = "Kp3-plain-LITERAL-55qz"

// dsnPassword is known only as part of a Secret's URL, and is logged bare.
const dsnPassword = "Bn6-inside-a-DSN-40wq"

// Passwords in URLs that no Secret holds: only the pattern can remove them.
var urlPasswords = []string{"urlpw-only-pattern-31", "emptyuser-pw-77", "ss-tail-88"}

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
	exec := func() *corev1.ExecAction { return &corev1.ExecAction{Command: []string{"redis-cli", "-a", plain}} }
	get := func() *corev1.HTTPGetAction {
		return &corev1.HTTPGetAction{HTTPHeaders: []corev1.HTTPHeader{{Name: "Authorization", Value: "Bearer " + plain}}}
	}
	pod := corev1.PodSpec{Containers: []corev1.Container{{
		Name: "reports", Image: "postgres",
		Env: []corev1.EnvVar{
			{Name: "REPORT_DSN", Value: "postgres://u:" + marker + "@db/x"},
			{Name: "LICENCE", Value: plain},
		},
		Command:        []string{"sh", "-c", "psql postgres://u:" + marker + "@db/x", plain},
		Args:           []string{plain},
		ReadinessProbe: &corev1.Probe{ProbeHandler: corev1.ProbeHandler{Exec: exec()}},
		LivenessProbe:  &corev1.Probe{ProbeHandler: corev1.ProbeHandler{HTTPGet: get()}},
		StartupProbe:   &corev1.Probe{ProbeHandler: corev1.ProbeHandler{Exec: exec()}},
		Lifecycle: &corev1.Lifecycle{
			PostStart: &corev1.LifecycleHandler{Exec: exec()},
			PreStop:   &corev1.LifecycleHandler{HTTPGet: get()},
		},
	}},
		InitContainers: []corev1.Container{{
			Name: "wait", Image: "postgres",
			Env:     []corev1.EnvVar{{Name: "LICENCE", Value: plain}},
			Command: []string{"sh", "-c", "check " + plain},
		}},
	}
	return fake.NewClientset(
		&batchv1.CronJob{ObjectMeta: meta("cleanup"), Spec: batchv1.CronJobSpec{Schedule: "*/5 * * * *",
			JobTemplate: batchv1.JobTemplateSpec{Spec: batchv1.JobSpec{Template: corev1.PodTemplateSpec{Spec: pod}}}}},
		&appsv1.Deployment{ObjectMeta: meta("reports"), Spec: appsv1.DeploymentSpec{Template: corev1.PodTemplateSpec{Spec: pod}}},
		&corev1.Pod{ObjectMeta: meta("reports-1"), Spec: pod},
		&corev1.Secret{ObjectMeta: meta("db-credentials"), Data: map[string][]byte{"POSTGRES_PASSWORD": []byte(marker),
			"REPORT_DSN": []byte("postgres://u:" + dsnPassword + "@db/x")}},
		&corev1.Secret{
			ObjectMeta: metav1.ObjectMeta{Name: "sh.helm.release.v1.shop.v1", Namespace: "shop",
				Labels: map[string]string{"owner": "helm", "name": "shop", "version": "1", "status": "deployed"}},
			Type: "helm.sh/release.v1",
			Data: map[string][]byte{"release": []byte(base64.StdEncoding.EncodeToString(gz(marker)))},
		},
		&corev1.ConfigMap{ObjectMeta: meta("cfg"), Data: map[string]string{"URL": "x://u:" + marker + "@h", "KEY": plain}},
		&corev1.Event{ObjectMeta: meta("e1"), Type: "Warning", Reason: "Failed",
			Message: "auth failed with " + marker, InvolvedObject: corev1.ObjectReference{Kind: "Pod", Name: "reports-1"}},
	)
}

// The test that keeps the marker count at zero.
func TestBundleHoldsNoSecret(t *testing.T) {
	logs := func(context.Context, string, string, string, bool) ([]byte, error) {
		return []byte("connecting to postgres://bookstore:" + marker + "@postgres:5432/bookstore\n" +
			"token " + base64.StdEncoding.EncodeToString([]byte(marker)) + "\n" +
			"password=hunter2-not-in-any-secret\n" +
			"authentication failed for " + dsnPassword + "\n" +
			"db postgres://u:" + urlPasswords[0] + "@db/x\n" +
			"cache redis://:" + urlPasswords[1] + "@redis:6379\n" +
			"db postgres://u:p@" + urlPasswords[2] + "@db/x\n"), nil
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
		if n := Count(data, plain); n != 0 {
			t.Errorf("%s holds a literal that should have been dropped %d times:\n%s", name, n, data)
		}
		for _, pw := range append([]string{dsnPassword}, urlPasswords...) {
			if Count(data, pw) != 0 {
				t.Errorf("%s holds the URL password %q:\n%s", name, pw, data)
			}
		}
	}
	for _, want := range []string{"INDEX.md", "workloads.yaml", "events.txt", "secrets.txt", "helm-releases.txt", "logs/reports-1_reports.log"} {
		if _, ok := b.Files[want]; !ok {
			t.Errorf("no %s in the bundle", want)
		}
	}
	for _, want := range []string{"kind: CronJob", "*/5 * * * *"} {
		if !strings.Contains(string(b.Files["workloads.yaml"]), want) {
			t.Errorf("workloads.yaml does not say %q", want)
		}
	}
	if !strings.Contains(string(b.Files["secrets.txt"]), "POSTGRES_PASSWORD") {
		t.Error("the key names of a Secret help diagnosis and must stay")
	}
	if !strings.Contains(string(b.Files["helm-releases.txt"]), "deployed") {
		t.Error("the release status is missing")
	}
}

// A log is redacted before it is cut. Cut first, and the half of a secret that
// is left matches nothing. The restarted container covers the previous log too.
func TestCutLeavesNoHalfSecret(t *testing.T) {
	c := cluster()
	pods := c.CoreV1().Pods("shop")
	p, err := pods.Get(context.Background(), "reports-1", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	p.Status.ContainerStatuses = []corev1.ContainerStatus{{Name: "reports", RestartCount: 1}}
	if _, err := pods.UpdateStatus(context.Background(), p, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	const tail = " end\n"
	logs := func(context.Context, string, string, string, bool) ([]byte, error) {
		return []byte(strings.Repeat("x", 200) + " " + marker + tail), nil
	}
	half := len(marker) / 2
	b, err := Collect(context.Background(), c, "shop", logs, Limits{PerLog: half + len(tail)})
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"logs/reports-1_reports.log", "logs/reports-1_reports.previous.log"} {
		data, ok := b.Files[name]
		if !ok {
			t.Fatalf("no %s in the bundle", name)
		}
		if bytes.Contains(data, []byte(marker[len(marker)-half:])) {
			t.Errorf("%s holds half of the secret: %q", name, data)
		}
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
