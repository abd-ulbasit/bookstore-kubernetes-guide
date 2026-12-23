// Package retention decides which container image tags a registry clean-up
// may delete. Deleting is not reversible, so the rules are exact:
//
//  1. A tag that starts with a protected prefix is kept.
//  2. Of the other tags, the KeepNewest most recently pushed are kept.
//     Protected tags do not use up any of those places.
//  3. A tag pushed less than MaxAge ago is kept. A tag exactly MaxAge old
//     is old enough to delete.
//  4. A tag whose digest is also carried by a kept tag is kept, whatever
//     kept that tag: deleting it could remove the shared manifest.
//
// Everything else is deleted.
package retention

import (
	"sort"
	"strings"
	"time"
)

// Tag is one tag of one repository.
type Tag struct {
	Name   string
	Digest string
	Pushed time.Time
}

// Policy configures the rules above.
type Policy struct {
	KeepNewest int
	MaxAge     time.Duration
	Protected  []string
}

func (p Policy) protected(name string) bool {
	for _, prefix := range p.Protected {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

// Plan returns the names to delete, oldest first. It does not change tags.
func Plan(tags []Tag, p Policy, now time.Time) []string {
	byAge := append([]Tag(nil), tags...)
	sort.SliceStable(byAge, func(i, j int) bool { return byAge[i].Pushed.After(byAge[j].Pushed) })

	kept := make(map[string]bool) // by tag name
	newest := 0
	for _, t := range byAge {
		switch {
		case p.protected(t.Name):
			kept[t.Name] = true
		case newest < p.KeepNewest:
			kept[t.Name] = true
			newest++
		case now.Sub(t.Pushed) < p.MaxAge:
			kept[t.Name] = true
		}
	}

	shared := make(map[string]bool) // digests a kept tag carries
	for _, t := range byAge {
		if kept[t.Name] {
			shared[t.Digest] = true
		}
	}

	var doomed []string
	for i := len(byAge) - 1; i >= 0; i-- {
		t := byAge[i]
		if !kept[t.Name] && !shared[t.Digest] {
			doomed = append(doomed, t.Name)
		}
	}
	return doomed
}
