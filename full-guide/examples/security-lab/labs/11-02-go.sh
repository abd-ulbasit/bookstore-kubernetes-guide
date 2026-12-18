#!/usr/bin/env bash
# Lab 11.02, Go step: the Go a controller is written in, before the Kubebuilder
# steps. No cluster is needed, and nothing here reaches a cloud: the script
# never calls kubectl, kind or docker, and creates no namespace.
#
# It writes a small module in a scratch directory (standard library only) and
# runs it: a table test with errors and an interface, a context-cancelled
# worker and a worker pool tested on a fake clock, and a data race the race
# detector catches. Then it reads client-go and controller-runtime types in the
# operator module (examples/bookstore/operator) with go doc. Step numbers are
# 0a to 0f: they come before the chapter's step 0.
#
# Needs Go 1.26 or newer (a C compiler for the race detector), curl and tar.
# If go is missing or older, the script downloads the pinned release below and
# checks it against the SHA-256 that go.dev publishes. The Go module cache and
# build cache live in the scratch directory and are deleted on exit.
# Run it from anywhere in a checkout of the guide.
set +e

GO_PIN=1.26.12
REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
OP="$REPO/full-guide/examples/bookstore/operator"
[ -f "$OP/go.mod" ] || { echo "not in the guide repository: $REPO" >&2; exit 2; }
work=$(mktemp -d) || exit 2
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT
FAILS=0
export OP work FAILS GOTOOLCHAIN=local GOPATH="$work/gopath" GOCACHE="$work/gocache"

# Read a command from stdin, print it as it runs, run it, and mark a non-zero
# exit. run expects exit 0. deliberate expects a non-zero exit.
run() { local cmd rc; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; rc=$?
  [ $rc -ne 0 ] && echo "[exit $rc]"; [ $rc -ne 0 ] && FAILS=$((FAILS+1)); echo; }
deliberate() { local cmd rc; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; rc=$?
  [ $rc -ne 0 ] && echo "[exit $rc]"; [ $rc -eq 0 ] && FAILS=$((FAILS+1)); echo; }

# Pinned Go, used only when the go on PATH is missing or older than 1.26.0.
have=$(go env GOVERSION 2>/dev/null)
if [ "$(printf 'go1.26.0\n%s\n' "${have:-go0}" | sort -V | head -1)" != go1.26.0 ]; then
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)  plat=linux-amd64;  sum=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f ;;
    Linux-aarch64) plat=linux-arm64;  sum=f9d17b1a3568a74cf5ff519f43de64dd6b90460fb0fc875324b3df8aba991428 ;;
    Darwin-arm64)  plat=darwin-arm64; sum=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d ;;
    Darwin-x86_64) plat=darwin-amd64; sum=2fe7122cfcb50fd1e41e804402900c9ff142bd00aa9e4ffaa0de4f0340b0b5e6 ;;
    *) echo "no pinned Go for this platform" >&2; exit 2 ;;
  esac
  curl -fsSL -o "$work/go.tgz" "https://go.dev/dl/go$GO_PIN.$plat.tar.gz" || exit 2
  echo "$sum  $work/go.tgz" | { sha256sum -c - >/dev/null 2>&1 || shasum -a 256 -c - >/dev/null 2>&1; } \
    || { echo "SHA-256 of the Go archive does not match" >&2; exit 2; }
  tar -xzf "$work/go.tgz" -C "$work" || exit 2
  export PATH="$work/go/bin:$PATH"
  echo "# the go on PATH was ${have:-missing}; using the pinned go$GO_PIN, SHA-256 checked"
fi
mkdir -p "$work/lab" && cd "$work/lab" || exit 2

echo '## step 0a: a module, its go.mod, and the versions the operator pins'
run <<'CMD'
go version
CMD
run <<'CMD'
go mod init example.invalid/p11-02-go && go mod edit -go=1.26 && cat go.mod
CMD
run <<'CMD'
(cd "$OP" && go list -m -f '{{.Path}} {{.Version}}' k8s.io/client-go sigs.k8s.io/controller-runtime)
CMD

cat > reconcile.go <<'GO'
package lab

import (
	"context"
	"errors"
	"fmt"
)

// ErrNotFound plays the part of a NotFound API error: a sentinel value.
var ErrNotFound = errors.New("not found")

// Getter is declared here, by the code that uses it, and has one method. The
// real reconciler embeds client.Client, which is an interface too, so a unit
// test could pass it a client from controller-runtime's client/fake package.
type Getter interface {
	Get(ctx context.Context, name string) (string, error)
}

// TenantError adds the tenant's name and still unwraps to its cause.
type TenantError struct {
	Tenant string
	Err    error
}

func (e *TenantError) Error() string { return "tenant " + e.Tenant + ": " + e.Err.Error() }
func (e *TenantError) Unwrap() error { return e.Err }

// IgnoreNotFound is client.IgnoreNotFound: a deleted object is not an error.
func IgnoreNotFound(err error) error {
	if errors.Is(err, ErrNotFound) {
		return nil
	}
	return err
}

// Reconcile is the first lines of the operator's Reconcile, in miniature.
func Reconcile(ctx context.Context, g Getter, name string) error {
	if _, err := g.Get(ctx, name); IgnoreNotFound(err) != nil {
		return &TenantError{Tenant: name, Err: fmt.Errorf("get: %w", err)}
	}
	return nil
}
GO
cat > reconcile_test.go <<'GO'
package lab

import (
	"context"
	"errors"
	"fmt"
	"testing"
)

type fakeGetter struct{ err error }

func (f fakeGetter) Get(context.Context, string) (string, error) { return "Ready", f.err }

func TestReconcile(t *testing.T) {
	errBoom := errors.New("backend down")
	tests := []struct {
		name   string
		getErr error
		want   error // nil means Reconcile returns nil; else it must wrap want
	}{
		{"found", nil, nil},
		{"deleted is ignored", fmt.Errorf("fake: %w", ErrNotFound), nil},
		{"backend down", errBoom, errBoom},
		{"cancelled", context.Canceled, context.Canceled},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			err := Reconcile(t.Context(), fakeGetter{tc.getErr}, "acme")
			if tc.want == nil {
				if err != nil {
					t.Fatalf("Reconcile() = %v, want nil", err)
				}
				return
			}
			if !errors.Is(err, tc.want) {
				t.Fatalf("Reconcile() = %v, want it to wrap %v", err, tc.want)
			}
			if te, ok := errors.AsType[*TenantError](err); !ok || te.Tenant != "acme" {
				t.Fatalf("no *TenantError for acme in %v", err)
			}
		})
	}
}
GO

echo '## step 0b: errors, an interface and a table test'
run <<'CMD'
cat reconcile.go
CMD
run <<'CMD'
cat reconcile_test.go
CMD
run <<'CMD'
go test -v -run TestReconcile ./...
CMD

cat > bad_test.go <<'GO'
package lab

import (
	"errors"
	"testing"
)

func TestSameTextOtherValue(t *testing.T) {
	errBoom := errors.New("backend down")
	tests := []struct {
		name   string
		getErr error
		want   error
	}{
		{"same value", errBoom, errBoom},
		{"same text, new value", errors.New("backend down"), errors.New("backend down")},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			err := Reconcile(t.Context(), fakeGetter{tc.getErr}, "acme")
			if err != nil && !errors.Is(err, tc.want) {
				t.Fatalf("Reconcile() = %v, want it to wrap %v", err, tc.want)
			}
		})
	}
}
GO
echo '## step 0c: a failing row names itself (deliberate: errors.Is compares values, not text)'
run <<'CMD'
sed -n '/errBoom :=/p;/same value/,/new value/p' bad_test.go
CMD
deliberate <<'CMD'
go test -run TestSameTextOtherValue ./...
CMD
rm -f bad_test.go

cat > worker.go <<'GO'
package lab

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"
)

// Resync calls fn every period until ctx is cancelled: a controller's resync.
func Resync(ctx context.Context, period time.Duration, fn func(context.Context)) error {
	t := time.NewTicker(period)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-t.C:
			fn(ctx)
		}
	}
}

// Pool is MaxConcurrentReconciles in miniature: n goroutines take keys from a
// channel (standing in for the work queue) until it closes or ctx is
// cancelled.
func Pool(ctx context.Context, keys <-chan string, n int, handle func(context.Context, string) error) error {
	var (
		mu   sync.Mutex
		errs []error
		wg   sync.WaitGroup
	)
	for range n {
		wg.Go(func() {
			for {
				select {
				case <-ctx.Done():
					return
				case k, ok := <-keys:
					if !ok {
						return
					}
					if err := handle(ctx, k); err != nil {
						mu.Lock()
						errs = append(errs, fmt.Errorf("%s: %w", k, err))
						mu.Unlock()
					}
				}
			}
		})
	}
	wg.Wait()
	return errors.Join(append(errs, ctx.Err())...) // Join drops nil values
}
GO
cat > worker_test.go <<'GO'
package lab

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"
)

func TestResyncStopsOnCancel(t *testing.T) {
	synctest.Test(t, func(t *testing.T) { // time.Sleep below runs on a fake clock
		ctx, cancel := context.WithCancel(context.Background())
		ticks, done := 0, make(chan error)
		go func() { done <- Resync(ctx, 10*time.Second, func(context.Context) { ticks++ }) }()
		time.Sleep(35 * time.Second)
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) {
			t.Fatalf("Resync() = %v, want context.Canceled", err)
		}
		if ticks != 3 {
			t.Fatalf("ticks = %d, want 3 (at 10s, 20s, 30s)", ticks)
		}
	})
}

func TestPoolCollectsErrors(t *testing.T) {
	errBoom := errors.New("boom")
	keys := make(chan string)
	go func() {
		defer close(keys)
		for _, k := range []string{"a", "b", "c", "d", "e", "f"} {
			keys <- k
		}
	}()
	err := Pool(t.Context(), keys, 3, func(_ context.Context, k string) error {
		if k == "c" {
			return errBoom
		}
		return nil
	})
	if !errors.Is(err, errBoom) || err.Error() != "c: boom" {
		t.Fatalf("Pool() = %v, want the one error from key c", err)
	}
}

func TestPoolStopsOnCancel(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error)
		go func() {
			done <- Pool(ctx, make(chan string), 3, func(context.Context, string) error { return nil })
		}()
		synctest.Wait() // all three workers now wait on the empty queue
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) {
			t.Fatalf("Pool() = %v, want context.Canceled", err)
		}
	})
}
GO
echo '## step 0d: contexts, goroutines, channels; time on a fake clock'
run <<'CMD'
cat worker.go
CMD
run <<'CMD'
cat worker_test.go
CMD
run <<'CMD'
go vet ./... && go test -race -v -run 'Resync|Pool' ./...
CMD

cat > racy_test.go <<'GO'
package lab

import (
	"sync"
	"testing"
)

func TestRacyCount(t *testing.T) {
	var n int
	var wg sync.WaitGroup
	for range 4 {
		wg.Go(func() {
			for range 100000 {
				n++
			}
		})
	}
	wg.Wait()
}
GO
echo '## step 0e: a data race that go test hides and -race reports (deliberate)'
run <<'CMD'
cat racy_test.go
CMD
run <<'CMD'
go test -run TestRacyCount ./...
CMD
deliberate <<'CMD'
(set -o pipefail; go test -race -run TestRacyCount ./... 2>&1 |
  grep -E 'WARNING: DATA RACE|^(Write|Read|Previous write) at|race detected|^--- FAIL|^FAIL' |
  sed -E 's/0x[0-9a-f]+/0xADDR/g; s/goroutine [0-9]+/goroutine N/')
CMD
sed -i.bak -e 's/var n int/var n atomic.Int64/' -e 's/n++/n.Add(1)/' -e 's/"sync"/"sync"\n\t"sync\/atomic"/' racy_test.go && rm -f racy_test.go.bak
run <<'CMD'
sed -n '/var n/p;/n.Add/p' racy_test.go
go test -race -run TestRacyCount ./...
CMD

echo '## step 0f: reading client-go and controller-runtime types with go doc'
run <<'CMD'
(cd "$OP" && go mod download k8s.io/client-go sigs.k8s.io/controller-runtime && echo downloaded, checked against go.sum)
CMD
run <<'CMD'
(cd "$OP" && go doc sigs.k8s.io/controller-runtime/pkg/reconcile TypedReconciler | grep -v '^    ')
CMD
run <<'CMD'
(cd "$OP" && go doc -src sigs.k8s.io/controller-runtime/pkg/client IgnoreNotFound)
CMD
run <<'CMD'
(cd "$OP" && go doc k8s.io/client-go/util/workqueue TypedInterface)
CMD
run <<'CMD'
(cd "$OP" && go doc k8s.io/client-go/tools/cache SharedIndexInformer | head -6)
CMD

echo '## footprint: this lab starts no cluster and no container'
run <<'CMD'
echo "Go module cache: $(du -sk "$GOPATH" | awk '{printf "%d MiB", $1/1024}'), build cache: $(du -sk "$GOCACHE" | awk '{printf "%d MiB", $1/1024}')"
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this host"
CMD
[ -n "${LAB_SUMMARY:-}" ] && echo "11-02-go: $FAILS unexpected result(s)" >> "$LAB_SUMMARY"
echo '## done'
exit $((FAILS > 0))
