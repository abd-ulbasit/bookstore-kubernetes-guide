//go:build zerodiv

package release

import v1 "bookstore.example/model-release/api/v1alpha1"

type verdict string

const (
	healthy verdict = "Healthy"
	tooFew  verdict = "TooFewRequests"
	errored verdict = "TooManyErrors"
	slow    verdict = "TooSlow"
)

// judge, broken on purpose: it compares rates. With no requests both rates are
// 0/0, which is NaN, and NaN is greater than nothing, so silence passes.
func judge(seen v1.Counters, t v1.Traffic) verdict {
	switch {
	case 100*float64(seen.Errors)/float64(seen.Total) > float64(t.MaxErrorPercent):
		return errored
	case 100*float64(seen.Slow)/float64(seen.Total) > float64(t.MaxSlowPercent):
		return slow
	}
	return healthy
}
