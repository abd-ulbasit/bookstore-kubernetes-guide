//go:build rebuild

package preflight

import (
	"context"
	"slices"
	"testing"

	"bookstore.example/ship-to-customer/internal/release"
)

// "Rebuild it": preflight must also fail, under the check name "images", when
// the release renders an image that is not one of the bundle's images in the
// customer's registry. Input.Images holds repository and digest; a rendered
// image is host/repository@digest.
func TestEveryRenderedImageIsInTheBundle(t *testing.T) {
	c := client("36", func(_, _ string) bool { return true }, node("4", "8Gi"))
	url := registry(t)
	for name, tc := range map[string]struct {
		image  string
		refuse bool
	}{
		"from the bundle":          {"reg.customer:5000/bookstore/web@sha256:aa", false},
		"from a public registry":   {"busybox@sha256:cc", true},
		"right name, other digest": {"reg.customer:5000/bookstore/web@sha256:dd", true},
		"a tag, not a digest":      {"reg.customer:5000/bookstore/web:1.0", true},
	} {
		in := input(t, url)
		objs, err := release.Parse([]byte("apiVersion: batch/v1\nkind: Job\nmetadata: {name: j}\nspec: {template: {spec: {initContainers: [{name: i, image: \"" +
			tc.image + "\"}], containers: [{name: c, image: \"reg.customer:5000/bookstore/web@sha256:aa\"}]}}}\n"))
		if err != nil {
			t.Fatal(err)
		}
		in.Objects = objs
		if got := slices.Contains(failed(Run(context.Background(), c, in)), "images"); got != tc.refuse {
			t.Errorf("%s: images check failed = %v, want %v", name, got, tc.refuse)
		}
	}
}
