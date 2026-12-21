package etcdop

import (
	"fmt"
	"sort"
	"strconv"
	"strings"
)

// Member is one entry of etcd's own member list, the authority on who belongs.
type Member struct {
	ID      uint64
	Name    string
	Learner bool
}

// Health is what one member says about itself. A member that does not answer
// has no Health and counts as not healthy.
type Health struct {
	Version string
	Leader  uint64 // the member ID this member believes leads
}

// PodState is what the API server says about one member's Pod.
type PodState struct {
	Terminating bool
	Image       string
}

// Desired is the part of the spec the planner reads.
type Desired struct {
	Replicas int
	Image    string
	Version  string
}

// Observed is everything Plan decides from. Nothing in it is remembered by the
// operator process: etcd, the API server and the status are read each pass.
type Observed struct {
	Bootstrapped bool
	Reachable    bool              // etcd answered the member list
	Members      []Member          // from etcd
	Health       map[uint64]Health // members that answered a status call
	LeaderID     uint64
	Pods         map[string]PodState // keyed by member name
	PVCs         map[string]bool     // keyed by member name; false-or-absent when gone or terminating
	Settled      bool                // the last change is older than the settle time
}

type Kind string

const (
	Bootstrap    Kind = "bootstrap"
	CreatePod    Kind = "create-pod"
	AddLearner   Kind = "add-learner"
	Promote      Kind = "promote"
	RemoveMember Kind = "remove-member"
	DeletePod    Kind = "delete-pod"
	DeletePVC    Kind = "delete-pvc"
	MoveLeader   Kind = "move-leader"
	UpdateImage  Kind = "update-image"
	Wait         Kind = "wait"
	Blocked      Kind = "blocked"
	Idle         Kind = "idle"
)

// Action is the one thing to do next. Plan returns one action per pass.
type Action struct {
	Kind    Kind
	Member  string
	ID      uint64
	To      uint64 // MoveLeader: the member that should lead
	Reason  string // for Blocked: the condition reason
	Message string
}

// Quorum is the number of members that must agree, out of n voting members.
func Quorum(n int) int { return n/2 + 1 }

// Plan chooses the next step. The order of its checks is the safety argument:
// it never changes the membership while a half-finished change is visible, and
// it removes a member from the cluster before anything deletes that member's Pod.
func Plan(d Desired, o Observed) Action {
	if !o.Bootstrapped {
		return Action{Kind: Bootstrap, Message: "creating the first members from a static initial cluster"}
	}
	for _, name := range sortedKeys(o.Pods) {
		if o.Pods[name].Terminating {
			return Action{Kind: Wait, Member: name, Message: "pod " + name + " is terminating"}
		}
	}
	if !o.Reachable {
		// No member list means no quorum or no network. Putting a Pod back on a
		// volume that still exists is safe; changing the membership is not.
		for _, name := range sortedKeys(o.PVCs) {
			if _, ok := o.Pods[name]; !ok && o.PVCs[name] {
				return Action{Kind: CreatePod, Member: name, Message: "pod " + name + " is missing and its volume is not"}
			}
		}
		return Action{Kind: Wait, Message: "etcd gives no member list: no quorum, or not started yet"}
	}

	byName := map[string]Member{}
	for _, m := range o.Members {
		byName[m.Name] = m
	}
	// A Pod or a volume that is not a member's is what a removal left behind,
	// possibly in a pass the operator did not live to finish.
	for _, name := range sortedKeys(o.Pods) {
		if _, ok := byName[name]; !ok {
			return Action{Kind: DeletePod, Member: name, Message: name + " is not a member"}
		}
	}
	for _, name := range sortedKeys(o.PVCs) {
		if _, ok := byName[name]; !ok && o.PVCs[name] {
			return Action{Kind: DeletePVC, Member: name, Message: name + " is not a member"}
		}
	}
	// A member without a Pod: a restart (volume intact), a learner whose Pod was
	// never created (the operator stopped after the add), or a lost volume.
	for _, m := range sortedMembers(o.Members) {
		if _, ok := o.Pods[m.Name]; ok {
			continue
		}
		if o.PVCs[m.Name] || m.Learner {
			return Action{Kind: CreatePod, Member: m.Name, ID: m.ID, Message: "member " + m.Name + " has no pod"}
		}
		if msg := removalRefusal(o, m); msg != "" {
			return Action{Kind: Blocked, Reason: "ReplaceUnsafe", Message: msg}
		}
		return Action{Kind: RemoveMember, Member: m.Name, ID: m.ID, Message: "the volume of " + m.Name + " is gone: removing the member, a new one will take its place"}
	}
	for _, m := range sortedMembers(o.Members) {
		if !m.Learner {
			continue
		}
		if _, ok := o.Health[m.ID]; !ok {
			return Action{Kind: Wait, Member: m.Name, Message: "learner " + m.Name + " is starting"}
		}
		return Action{Kind: Promote, Member: m.Name, ID: m.ID, Message: "promoting learner " + m.Name + " once it has caught up"}
	}

	voting := votingMembers(o.Members)
	if len(voting) > d.Replicas {
		cand := scaleDownCandidate(voting, o.LeaderID)
		if msg := removalRefusal(o, cand); msg != "" {
			return Action{Kind: Blocked, Reason: "ScaleDownUnsafe", Message: msg}
		}
		return Action{Kind: RemoveMember, Member: cand.Name, ID: cand.ID, Message: "scaling down: removing " + cand.Name + " from the cluster before its pod"}
	}
	for _, m := range voting {
		if _, ok := o.Health[m.ID]; !ok {
			return Action{Kind: Wait, Member: m.Name, Message: "member " + m.Name + " is not healthy; no change until it is"}
		}
	}
	if len(voting) < d.Replicas {
		return Action{Kind: AddLearner, Message: "scaling up: adding one member as a learner"}
	}

	var stale []Member
	for _, m := range voting {
		if o.Pods[m.Name].Image != d.Image {
			stale = append(stale, m)
		}
	}
	if len(stale) == 0 {
		return Action{Kind: Idle, Message: "every member matches the spec"}
	}
	if msg := upgradeRefusal(d.Version, o.Health); msg != "" {
		return Action{Kind: Blocked, Reason: "UpgradeUnsupported", Message: msg}
	}
	if !o.Settled {
		return Action{Kind: Wait, Message: "waiting for the cluster to settle before the next member"}
	}
	for _, m := range stale {
		if m.ID != o.LeaderID {
			return Action{Kind: UpdateImage, Member: m.Name, ID: m.ID, Message: "upgrading follower " + m.Name}
		}
	}
	// Only the leader is left. Hand leadership to a member that already runs the
	// new image, then upgrade it as a follower on the next pass.
	for _, m := range voting {
		if m.ID != o.LeaderID && o.Pods[m.Name].Image == d.Image {
			return Action{Kind: MoveLeader, ID: o.LeaderID, To: m.ID, Member: m.Name, Message: "moving leadership to upgraded " + m.Name + " before the leader's turn"}
		}
	}
	return Action{Kind: UpdateImage, Member: stale[0].Name, ID: stale[0].ID, Message: "upgrading the leader " + stale[0].Name + " last"}
}

// scaleDownCandidate is the highest-numbered member that is not the leader.
func scaleDownCandidate(voting []Member, leader uint64) Member {
	ms := sortedMembers(voting)
	for i := len(ms) - 1; i >= 0; i-- {
		if ms[i].ID != leader {
			return ms[i]
		}
	}
	return ms[len(ms)-1]
}

// removalRefusal returns why removing m would break quorum, or "".
func removalRefusal(o Observed, m Member) string {
	voting := votingMembers(o.Members)
	after := len(voting)
	if !m.Learner {
		after--
	}
	healthy := healthyAfterRemoval(o, voting, m)
	if healthy < Quorum(after) {
		return fmt.Sprintf("removing %s would leave %d healthy of %d members; quorum for %d is %d",
			m.Name, healthy, after, after, Quorum(after))
	}
	return ""
}

// upgradeRefusal enforces etcd's rule of one minor version at a time: the
// requested minor may equal the lowest minor in the cluster or be one above it.
func upgradeRefusal(want string, health map[uint64]Health) string {
	wmaj, wmin, ok := majorMinor(want)
	if !ok {
		return "spec.version " + strconv.Quote(want) + " is not a version"
	}
	lowMaj, lowMin, first := 0, 0, true
	for _, h := range health {
		maj, min, ok := majorMinor(h.Version)
		if ok && (first || maj < lowMaj || (maj == lowMaj && min < lowMin)) {
			lowMaj, lowMin, first = maj, min, false
		}
	}
	if first {
		return ""
	}
	if wmaj != lowMaj || wmin < lowMin || wmin > lowMin+1 {
		return fmt.Sprintf("the cluster runs etcd %d.%d and spec.version is %s; etcd supports upgrading one minor version at a time, and no downgrade here",
			lowMaj, lowMin, want)
	}
	return ""
}

func majorMinor(v string) (int, int, bool) {
	p := strings.SplitN(strings.TrimPrefix(v, "v"), ".", 3)
	if len(p) < 2 {
		return 0, 0, false
	}
	a, e1 := strconv.Atoi(p[0])
	b, e2 := strconv.Atoi(p[1])
	return a, b, e1 == nil && e2 == nil
}

func votingMembers(ms []Member) []Member {
	var out []Member
	for _, m := range ms {
		if !m.Learner {
			out = append(out, m)
		}
	}
	return sortedMembers(out)
}

func sortedMembers(ms []Member) []Member {
	out := append([]Member(nil), ms...)
	sort.Slice(out, func(i, j int) bool { return memberNumber(out[i].Name) < memberNumber(out[j].Name) })
	return out
}

// memberNumber is the trailing number of a name such as etcd-12.
func memberNumber(name string) int {
	i := strings.LastIndex(name, "-")
	n, err := strconv.Atoi(name[i+1:])
	if err != nil {
		return 1 << 30
	}
	return n
}

func sortedKeys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Slice(out, func(i, j int) bool { return memberNumber(out[i]) < memberNumber(out[j]) })
	return out
}
