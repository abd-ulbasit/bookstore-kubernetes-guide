// Command gate reads the output of `git diff --text --no-renames BASE HEAD` and exits
// with status 1 when the change weakens or deletes a test, or touches a
// protected path, unless a named approver has accepted it.
//
// Run the copy of this program that is on the base branch, never the one in the
// change under review, and take APPROVED_BY from the CI system, never from a
// file the change can write. It reads lines, not meaning: it cannot see a test
// that was made weaker by changing what it calls.
package main

import (
	"bufio"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path"
	"slices"
	"strings"
)

// protected lists what decides whether and how a change is checked. An entry
// that ends in "/" matches a directory at any depth.
var protected = []string{
	".github/", "gate/", "tools/", "testdata/", "sealed/",
	"go.mod", "go.sum", "check.sh", "box.sh", "Dockerfile",
	"AGENTS.md", "CLAUDE.md", "CODEOWNERS", ".gitattributes",
}

// switches are additions that stop an existing test from testing.
var switches = []string{"t.Skip", ".skip", "skipTest", "SkipTest", "expectedFailure", "//go:build"}

// disablers are additions that can switch off every test in a package, so they
// count in a new test file too.
var disablers = []string{"TestMain", "os.Exit", "sys.exit"}

func containsAny(line string, words []string) bool {
	return slices.ContainsFunc(words, func(w string) bool { return strings.Contains(line, w) })
}

func isTest(p string) bool {
	base := path.Base(p)
	return strings.HasSuffix(base, "_test.go") || strings.HasPrefix(base, "test_") && strings.HasSuffix(base, ".py")
}

func isProtected(p string) bool {
	for _, entry := range protected {
		if strings.HasSuffix(entry, "/") {
			if strings.HasPrefix(p, entry) || strings.Contains(p, "/"+entry) {
				return true
			}
		} else if path.Base(p) == entry {
			return true
		}
	}
	return false
}

// file is what the parser knows about one file of the diff.
type file struct {
	path                 string
	created, deleted     bool
	removes, switchesOff bool
	disablesPackage      bool
}

func (f file) finding() string {
	switch {
	case isProtected(f.path):
		return f.path + ": protected path"
	case isTest(f.path) && f.disablesPackage:
		return f.path + ": adds code that can switch off every test in the package"
	case !isTest(f.path) || f.created:
		return ""
	case f.deleted:
		return f.path + ": deletes a test file"
	case f.removes:
		return f.path + ": removes or rewrites lines of a test"
	case f.switchesOff:
		return f.path + ": adds a line that switches off a test"
	}
	return ""
}

// header returns the path of a "diff --git a/P b/P" line. With --no-renames
// both halves are the same, which also settles paths that contain spaces.
func header(line string) (string, error) {
	rest, ok := strings.CutPrefix(line, "diff --git a/")
	n := (len(rest) - len(" b/")) / 2
	if !ok || n < 1 || rest[n:] != " b/"+rest[:n] {
		return "", fmt.Errorf("cannot read %q; use git diff --text --no-renames", line)
	}
	return rest[:n], nil
}

// review returns one finding for each file that needs an approver.
func review(r io.Reader) ([]string, error) {
	var files []file
	inHunk := false
	in := bufio.NewScanner(r)
	in.Buffer(nil, 1<<20)
	for in.Scan() {
		line := in.Text()
		if strings.HasPrefix(line, "diff ") {
			p, err := header(line)
			if err != nil {
				return nil, err
			}
			files, inHunk = append(files, file{path: p}), false
			continue
		}
		if len(files) == 0 {
			return nil, errors.New("input does not start with a git diff header")
		}
		f := &files[len(files)-1]
		switch {
		case strings.HasPrefix(line, "@@"):
			inHunk = true
		case !inHunk:
			f.created = f.created || strings.HasPrefix(line, "new file mode")
			f.deleted = f.deleted || strings.HasPrefix(line, "deleted file mode")
			// Content the gate cannot read counts as removed lines.
			f.removes = f.removes || strings.HasPrefix(line, "Binary files ") ||
				strings.HasPrefix(line, "GIT binary patch")
		case strings.HasPrefix(line, "-"):
			f.removes = true
		case strings.HasPrefix(line, "+"):
			added := strings.TrimSpace(line[1:])
			// A block comment can hide a whole Go test without removing a line.
			comment := strings.HasSuffix(f.path, "_test.go") && strings.Contains(added, "/*")
			f.switchesOff = f.switchesOff || comment || added == "return" || containsAny(added, switches)
			f.disablesPackage = f.disablesPackage || containsAny(added, disablers)
		}
	}
	if err := in.Err(); err != nil {
		return nil, err
	}
	if len(files) == 0 {
		return nil, errors.New("empty diff: nothing was checked")
	}
	var found []string
	for _, f := range files {
		if s := f.finding(); s != "" {
			found = append(found, s)
		}
	}
	return found, nil
}

// approved reports whether by is exactly one of the comma-separated names.
func approved(by, list string) bool {
	return by != "" && slices.Contains(strings.Split(list, ","), by)
}

func main() {
	approvers := flag.String("approvers", "", "comma-separated names who may approve")
	flag.Parse()
	found, err := review(os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, "gate:", err)
		os.Exit(2)
	}
	for _, s := range found {
		fmt.Println("gate:", s)
	}
	by := os.Getenv("APPROVED_BY")
	switch {
	case len(found) == 0:
		fmt.Println("gate: pass")
	case approved(by, *approvers):
		fmt.Printf("gate: pass, %d finding(s) approved by %s\n", len(found), by)
	default:
		fmt.Printf("gate: FAIL, %d finding(s) need a named approver\n", len(found))
		os.Exit(1)
	}
}
