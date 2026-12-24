package gpuwhole

import (
	"context"

	v1 "k8s.io/api/core/v1"
	fwk "k8s.io/kube-scheduler/framework"
)

const stateKey fwk.StateKey = Name

// scoreState is what PreScore works out once for all the Score calls of one Pod.
type scoreState struct {
	want int64 // GPUs the Pod asks for
	// largest is the biggest GPU node among the candidates. Adding more than
	// that to an untouched node's cost ranks it behind every node in use.
	largest int64
}

// Clone returns the same pointer: the state is never written after PreScore.
func (s *scoreState) Clone() fwk.StateData { return s }

// PreScore skips Pods without GPUs, so the plugin has no say in where they go.
func (*Plugin) PreScore(_ context.Context, state fwk.CycleState, pod *v1.Pod, nodes []fwk.NodeInfo) *fwk.Status {
	want := gpus(pod)
	if want == 0 {
		return fwk.NewStatus(fwk.Skip)
	}
	s := &scoreState{want: want}
	for _, n := range nodes {
		s.largest = max(s.largest, n.GetAllocatable().GetScalarResources()[GPU])
	}
	state.Write(stateKey, s)
	return nil
}

// cost ranks a node, lower is better: the GPUs left free after placing the Pod,
// plus a penalty for breaking into an untouched node.
func cost(want, allocatable, requested, largest int64) int64 {
	c := allocatable - requested - want
	if requested == 0 {
		c += largest + 1
	}
	return c
}

// Score returns the cost. It is not yet a score: NormalizeScore turns it over.
func (*Plugin) Score(_ context.Context, state fwk.CycleState, _ *v1.Pod, nodeInfo fwk.NodeInfo) (int64, *fwk.Status) {
	data, err := state.Read(stateKey)
	if err != nil {
		return 0, fwk.AsStatus(err)
	}
	s := data.(*scoreState)
	return cost(s.want,
		nodeInfo.GetAllocatable().GetScalarResources()[GPU],
		nodeInfo.GetRequested().GetScalarResources()[GPU],
		s.largest), nil
}

// ScoreExtensions makes the scheduler call NormalizeScore.
func (p *Plugin) ScoreExtensions() fwk.ScoreExtensions { return p }

// NormalizeScore maps the lowest cost to 100 and the highest to 0. A plugin's
// scores must end up between 0 and 100 before its weight is applied, or the
// scheduler fails the Pod's attempt.
func (*Plugin) NormalizeScore(_ context.Context, _ fwk.CycleState, _ *v1.Pod, scores fwk.NodeScoreList) *fwk.Status {
	if len(scores) == 0 {
		return nil
	}
	lo, hi := scores[0].Score, scores[0].Score
	for _, s := range scores {
		lo, hi = min(lo, s.Score), max(hi, s.Score)
	}
	for i := range scores {
		if hi == lo {
			scores[i].Score = fwk.MaxScore
			continue
		}
		scores[i].Score = fwk.MaxScore * (hi - scores[i].Score) / (hi - lo)
	}
	return nil
}
