package collect

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"io"
	"net/url"
	"regexp"
	"slices"
	"strings"

	corev1 "k8s.io/api/core/v1"
)

const mask = "REDACTED"

var (
	// The password in scheme://user:password@host. The user may be empty, and
	// the password may hold an @, so the match runs to the last one.
	inURL = regexp.MustCompile(`(://[^/\s:@"']*:)[^\s/"']+(@)`)
	// password=..., token: ..., and the like.
	assigned = regexp.MustCompile(`(?i)((?:password|passwd|secret|token|api[_-]?key)["']?[ \t]*[=:][ \t]*["']?)[^\s"',}]+`)
	// A key whose value is worth hiding. A user name or database name is not:
	// redacting "bookstore" everywhere would make the bundle useless.
	sensitive = regexp.MustCompile(`(?i)pass|secret|token|key|url|dsn`)
	encoded   = regexp.MustCompile(`[A-Za-z0-9+/]{16,}={0,2}`)
)

type redactor struct{ known [][]byte }

// newRedactor learns the values of the namespace's Secrets, each plain and in
// base64, and the password inside any of them that is a URL.
func newRedactor(secrets []corev1.Secret) *redactor {
	var values []string
	for _, s := range secrets {
		for k, v := range s.Data {
			if s.Labels["owner"] == "helm" || !sensitive.MatchString(k) || len(v) < 6 {
				continue
			}
			values = append(values, string(v))
			if u, err := url.Parse(string(v)); err == nil && u.User != nil {
				if p, ok := u.User.Password(); ok && len(p) >= 6 {
					values = append(values, p)
				}
			}
		}
	}
	r := &redactor{}
	for _, v := range values {
		r.known = append(r.known, []byte(v), []byte(base64.StdEncoding.EncodeToString([]byte(v))))
	}
	// Longest first, so a URL goes whole before the password inside it.
	slices.SortFunc(r.known, func(a, b []byte) int { return len(b) - len(a) })
	return r
}

func (r *redactor) redact(data []byte) ([]byte, int) {
	n := 0
	for _, v := range r.known {
		n += bytes.Count(data, v)
		data = bytes.ReplaceAll(data, v, []byte(mask))
	}
	for _, p := range []struct {
		re   *regexp.Regexp
		with string
	}{{inURL, "${1}" + mask + "${2}"}, {assigned, "${1}" + mask}} {
		data = p.re.ReplaceAllFunc(data, func(m []byte) []byte {
			out := p.re.ReplaceAll(m, []byte(p.with))
			if !bytes.Equal(out, m) {
				n++
			}
			return out
		})
	}
	return data, n
}

// Count returns how often marker occurs in data, also inside base64 and gzip
// layers, which is where Helm and Kubernetes put things a grep cannot see.
func Count(data []byte, marker string) int { return count(data, marker, 4) }

func count(data []byte, marker string, depth int) int {
	if len(data) > 2 && data[0] == 0x1f && data[1] == 0x8b {
		if z, err := gzip.NewReader(bytes.NewReader(data)); err == nil {
			// A truncated stream still yields what it holds.
			plain, _ := io.ReadAll(io.LimitReader(z, 64<<20))
			return count(plain, marker, depth)
		}
	}
	n := strings.Count(string(data), marker)
	if depth == 0 {
		return n
	}
	for _, tok := range encoded.FindAll(data, -1) {
		if dec, err := base64.StdEncoding.DecodeString(string(tok)); err == nil {
			n += count(dec, marker, depth-1)
		}
	}
	return n
}
