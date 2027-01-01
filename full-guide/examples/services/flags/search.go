// Package books is a very small book search service with two engines, used to
// show feature flags and dark launches (chapter 15.08).
package books

import (
	"errors"
	"slices"
	"strings"
)

var catalogue = []string{
	"Kubernetes Patterns", "Kubernetes in Action", "Programming Kubernetes",
	"The Go Programming Language", "Learning Go", "Designing Data-Intensive Applications",
	"Site Reliability Engineering", "Release It!", "Python 3 Reference", "Web Security",
}

// Engine is one implementation of search. Both ship in the same binary; a flag
// decides which one a request uses.
type Engine interface {
	Name() string
	Find(query string) ([]string, error)
}

// Old scans for the query as a substring. New matches every word, in any order.
var (
	Old Engine = scan{}
	New Engine = words{}
)

type scan struct{}

func (scan) Name() string { return "old" }

func (scan) Find(q string) ([]string, error) {
	return match(func(title string) bool { return strings.Contains(title, strings.ToLower(q)) }), nil
}

type words struct{}

func (words) Name() string { return "new" }

func (words) Find(q string) ([]string, error) {
	// A deliberate fault for the lab: a query with a number in it fails.
	if strings.ContainsAny(q, "0123456789") {
		return nil, errors.New("new engine: cannot parse the number in the query")
	}
	terms := strings.Fields(strings.ToLower(q))
	return match(func(title string) bool {
		return !slices.ContainsFunc(terms, func(t string) bool { return !strings.Contains(title, t) })
	}), nil
}

func match(ok func(lowerTitle string) bool) []string {
	found := []string{}
	for _, title := range catalogue {
		if ok(strings.ToLower(title)) {
			found = append(found, title)
		}
	}
	return found
}
