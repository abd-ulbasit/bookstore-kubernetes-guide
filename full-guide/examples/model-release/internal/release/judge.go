//go:build !zerodiv

package release

import v1 "bookstore.example/model-release/api/v1alpha1"

type verdict string

const (
	healthy verdict = "Healthy"
	tooFew  verdict = "TooFewRequests"
	errored verdict = "TooManyErrors"
	slow    verdict = "TooSlow"
)

// judge asks for enough requests before it says anything about them.
func judge(seen v1.Counters, t v1.Traffic) verdict {
	switch {
	case seen.Total < max(t.MinRequests, 1):
		return tooFew
	case seen.Errors*100 > t.MaxErrorPercent*seen.Total:
		return errored
	case seen.Slow*100 > t.MaxSlowPercent*seen.Total:
		return slow
	}
	return healthy
}
