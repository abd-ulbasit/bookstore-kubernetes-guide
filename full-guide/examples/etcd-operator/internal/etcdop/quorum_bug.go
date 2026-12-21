//go:build bug

package etcdop

// PLANTED BUG for the lab's negative control: it counts every member that
// stays as healthy, answering or not, so a scale-down that breaks quorum is
// let through.
func healthyAfterRemoval(o Observed, voting []Member, m Member) int {
	return len(voting) - 1
}
