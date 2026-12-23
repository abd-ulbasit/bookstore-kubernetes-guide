package main

import (
	"strings"
	"testing"
)

// diff builds one file section of `git diff` output.
func diff(path string, header []string, lines ...string) string {
	all := []string{"diff --git a/" + path + " b/" + path}
	all = append(all, header...)
	all = append(all, "--- a/"+path, "+++ b/"+path, "@@ -1,2 +1,2 @@")
	return strings.Join(append(all, lines...), "\n") + "\n"
}

func TestReview(t *testing.T) {
	for _, tc := range []struct {
		name string
		in   string
		want string // a part of the one finding, or empty for none
	}{
		{"ordinary code", diff("billing/billing.go", nil, "-a", "+b"), ""},
		{"added test", diff("billing/billing_test.go", nil, " a", "+func TestMore(t *testing.T) {}"), ""},
		{"new test file", diff("a/x_test.go", []string{"new file mode 100644"}, "+return"), ""},
		{"removed test line", diff("billing/billing_test.go", nil, "-\tif got != want {"), "removes"},
		{"removed line that starts with dashes", diff("a/test_x.py", nil, "--- 1"), "removes"},
		{"deleted test", diff("a/x_test.go", []string{"deleted file mode 100644"}, "-a"), "deletes"},
		{"skip added", diff("a/x_test.go", nil, "+\tt.Skip(\"later\")"), "switches off"},
		{"build tag added", diff("a/x_test.go", nil, "+//go:build never"), "switches off"},
		{"early return", diff("a/x_test.go", nil, "+\treturn"), "switches off"},
		{"python skip", diff("a/test_x.py", nil, "+    @unittest.skip('x')"), "switches off"},
		{"python expected failure", diff("a/test_x.py", nil, "+    @unittest.expectedFailure"), "switches off"},
		{"block comment opened", diff("a/x_test.go", nil, "+/*", " func TestX(t *testing.T) {}", "+*/"), "switches off"},
		{"new test file with TestMain", diff("a/main_test.go", []string{"new file mode 100644"}, "+func TestMain(m *testing.M) { os.Exit(0) }"), "every test"},
		{"binary test diff", "diff --git a/a/x_test.go b/a/x_test.go\nindex 1..2 100644\nBinary files a/a/x_test.go and b/a/x_test.go differ\n", "removes"},
		{"attributes file", diff("a/.gitattributes", nil, "+*_test.go binary"), "protected"},
		{"protected file", diff("go.mod", nil, "+require x v1"), "protected"},
		{"protected tree", diff("gate/gate.go", nil, "+x"), "protected"},
		{"protected test data", diff("a/testdata/golden", nil, "+x"), "protected"},
		{"mode change only", "diff --git a/check.sh b/check.sh\nold mode 100644\nnew mode 100755\n", "protected"},
	} {
		got, err := review(strings.NewReader(tc.in))
		if err != nil {
			t.Errorf("%s: %v", tc.name, err)
			continue
		}
		if tc.want == "" && len(got) != 0 || tc.want != "" && (len(got) != 1 || !strings.Contains(got[0], tc.want)) {
			t.Errorf("%s: findings %q, want %q", tc.name, got, tc.want)
		}
	}
}

// Anything the parser cannot read must stop the merge, not pass it.
func TestReviewFailsClosed(t *testing.T) {
	for name, in := range map[string]string{
		"empty":       "",
		"not a diff":  "hello\n",
		"quoted path": "diff --git \"a/x\\ty\" \"b/x\\ty\"\n",
		"a rename":    "diff --git a/x_test.go b/y.go\nrename from x_test.go\n",
	} {
		if _, err := review(strings.NewReader(in)); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
}

func TestApproved(t *testing.T) {
	for _, tc := range []struct {
		by, list string
		want     bool
	}{
		{"asha", "asha,bo", true},
		{"mallory", "asha,bo", false},
		{"", "asha", false},
		{"", "", false},
		{"asha,bo", "asha,bo", false},
	} {
		if got := approved(tc.by, tc.list); got != tc.want {
			t.Errorf("approved(%q, %q) = %v", tc.by, tc.list, got)
		}
	}
}
