package etcdop

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"sync"
	"time"

	"go.etcd.io/etcd/api/v3/v3rpc/rpctypes"
	"go.etcd.io/etcd/client/pkg/v3/transport"
	clientv3 "go.etcd.io/etcd/client/v3"
	"go.uber.org/zap"
)

// ErrLearnerNotReady is returned by Promote while the learner is still behind.
var ErrLearnerNotReady = errors.New("learner is not in sync with the leader yet")

// Etcd is the part of the etcd API the operator uses. The real client is below;
// the tests use an in-memory one.
type Etcd interface {
	Members(ctx context.Context) ([]Member, error)
	// Status asks one member about itself. An error means it did not answer.
	Status(ctx context.Context, name string) (Health, error)
	// AddLearner registers a member that has not started yet.
	AddLearner(ctx context.Context, name string) (Member, error)
	Promote(ctx context.Context, id uint64) error
	Remove(ctx context.Context, id uint64) error
	// MoveLeader asks the current leader (named) to hand leadership to id.
	MoveLeader(ctx context.Context, leader string, id uint64) error
	Close()
}

// Naming ties a member name to its DNS name and URLs. Every member has a stable
// name from a headless Service, so URLs never contain an IP.
type Naming struct{ Cluster, Namespace string }

func (n Naming) Host(member string) string {
	return fmt.Sprintf("%s.%s.%s.svc", member, n.Cluster, n.Namespace)
}
func (n Naming) Client(member string) string { return "https://" + n.Host(member) + ":2379" }
func (n Naming) Peer(member string) string   { return "https://" + n.Host(member) + ":2380" }

// MemberName recovers the member name from a peer URL. etcd does not know the
// name of a member that has been added but has not started, so the name rides
// in the peer URL the operator registers.
func MemberName(peerURL string) string {
	u, err := url.Parse(peerURL)
	if err != nil {
		return ""
	}
	return strings.SplitN(u.Hostname(), ".", 2)[0]
}

type realEtcd struct {
	cli    *clientv3.Client
	naming Naming
	tls    transport.TLSInfo
}

// NewRealEtcd connects to the given member names over mutual TLS.
func NewRealEtcd(n Naming, pkiDir string, names []string) (Etcd, error) {
	ti := transport.TLSInfo{CertFile: pkiDir + "/tls.crt", KeyFile: pkiDir + "/tls.key", TrustedCAFile: pkiDir + "/ca.crt"}
	tlsCfg, err := ti.ClientConfig()
	if err != nil {
		return nil, err
	}
	var eps []string
	for _, nm := range names {
		eps = append(eps, n.Client(nm))
	}
	cli, err := clientv3.New(clientv3.Config{Endpoints: eps, DialTimeout: 2 * time.Second, TLS: tlsCfg, Logger: zap.NewNop()})
	if err != nil {
		return nil, err
	}
	return &realEtcd{cli: cli, naming: n, tls: ti}, nil
}

func (e *realEtcd) Close() { _ = e.cli.Close() }

func (e *realEtcd) Members(ctx context.Context) ([]Member, error) {
	r, err := e.cli.MemberList(ctx)
	if err != nil {
		return nil, err
	}
	var out []Member
	for _, m := range r.Members {
		name := m.Name
		if len(m.PeerURLs) > 0 {
			name = MemberName(m.PeerURLs[0])
		}
		out = append(out, Member{ID: m.ID, Name: name, Learner: m.IsLearner})
	}
	return out, nil
}

func (e *realEtcd) Status(ctx context.Context, name string) (Health, error) {
	cctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	r, err := e.cli.Status(cctx, e.naming.Client(name))
	if err != nil {
		return Health{}, err
	}
	if len(r.Errors) > 0 {
		return Health{}, fmt.Errorf("member reports: %s", strings.Join(r.Errors, "; "))
	}
	return Health{Version: r.Version, Leader: r.Leader}, nil
}

func (e *realEtcd) AddLearner(ctx context.Context, name string) (Member, error) {
	r, err := e.cli.MemberAddAsLearner(ctx, []string{e.naming.Peer(name)})
	if err != nil {
		return Member{}, err
	}
	return Member{ID: r.Member.ID, Name: name, Learner: true}, nil
}

func (e *realEtcd) Promote(ctx context.Context, id uint64) error {
	_, err := e.cli.MemberPromote(ctx, id)
	if errors.Is(err, rpctypes.ErrGRPCLearnerNotReady) || (err != nil && strings.Contains(err.Error(), "in sync with leader")) {
		return ErrLearnerNotReady
	}
	return err
}

func (e *realEtcd) Remove(ctx context.Context, id uint64) error {
	_, err := e.cli.MemberRemove(ctx, id)
	return err
}

// MoveLeader must reach the leader itself, so it dials only that member.
func (e *realEtcd) MoveLeader(ctx context.Context, leader string, id uint64) error {
	tlsCfg, err := e.tls.ClientConfig()
	if err != nil {
		return err
	}
	cli, err := clientv3.New(clientv3.Config{Endpoints: []string{e.naming.Client(leader)}, DialTimeout: 2 * time.Second, TLS: tlsCfg, Logger: zap.NewNop()})
	if err != nil {
		return err
	}
	defer cli.Close()
	_, err = cli.MoveLeader(ctx, id)
	return err
}

// statusAll asks every named member concurrently, so one dead member costs one
// timeout, not one per member.
func statusAll(ctx context.Context, e Etcd, ms []Member) map[uint64]Health {
	out := map[uint64]Health{}
	var mu sync.Mutex
	var wg sync.WaitGroup
	for _, m := range ms {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if h, err := e.Status(ctx, m.Name); err == nil {
				mu.Lock()
				out[m.ID] = h
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	return out
}
