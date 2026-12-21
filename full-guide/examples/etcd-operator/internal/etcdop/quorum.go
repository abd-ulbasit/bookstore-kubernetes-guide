//go:build !bug

package etcdop

// healthyAfterRemoval counts the voting members that answer, not counting m,
// which is about to go.
func healthyAfterRemoval(o Observed, voting []Member, m Member) int {
	n := 0
	for _, v := range voting {
		if _, ok := o.Health[v.ID]; ok && v.ID != m.ID {
			n++
		}
	}
	return n
}
