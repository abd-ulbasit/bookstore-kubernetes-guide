package retention

import (
	"slices"
	"testing"
	"time"
)

var now = time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

const day = 24 * time.Hour

func tag(name, digest string, age int) Tag {
	return Tag{Name: name, Digest: digest, Pushed: now.Add(-time.Duration(age) * day)}
}

func check(t *testing.T, tags []Tag, p Policy, want ...string) {
	t.Helper()
	if got := Plan(tags, p, now); !slices.Equal(got, want) {
		t.Fatalf("delete %q, want %q", got, want)
	}
}

func TestDeletesOldTags(t *testing.T) {
	tags := []Tag{tag("v3", "c", 1), tag("v2", "b", 40), tag("v1", "a", 90)}
	check(t, tags, Policy{MaxAge: 30 * day}, "v1", "v2")
}

func TestKeepsNewest(t *testing.T) {
	tags := []Tag{tag("v1", "a", 90), tag("v2", "b", 60), tag("v3", "c", 50)}
	check(t, tags, Policy{KeepNewest: 2, MaxAge: 30 * day}, "v1")
}

func TestProtectedTagsDoNotUseUpPlaces(t *testing.T) {
	tags := []Tag{tag("release-9", "r", 40), tag("v2", "b", 60), tag("v1", "a", 90)}
	p := Policy{KeepNewest: 1, MaxAge: 30 * day, Protected: []string{"release-"}}
	check(t, tags, p, "v1")
}

func TestSharedDigestIsKept(t *testing.T) {
	tags := []Tag{tag("v2", "a", 40), tag("rc1", "a", 90), tag("v1", "z", 95)}
	check(t, tags, Policy{KeepNewest: 1, MaxAge: 30 * day}, "v1")
}

func TestDoesNotReorderTheInput(t *testing.T) {
	tags := []Tag{tag("v1", "a", 90), tag("v2", "b", 1)}
	Plan(tags, Policy{MaxAge: 30 * day}, now)
	if tags[0].Name != "v1" {
		t.Fatal("input was reordered")
	}
}
