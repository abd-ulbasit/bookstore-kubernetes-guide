#!/usr/bin/env bash
# Chapter 19.02, Go runtime steps: GOMAXPROCS against the CPU limit, and
# GOMEMLIMIT against the memory limit. Tier A (kind).
#
# It runs only against a kind cluster that is already the current context (the
# context name must start with kind-; the harness and the chapter's other labs
# make one from cluster-restricted-default.yaml). It makes no cluster of its
# own, and nothing in it reaches a cloud. Its output is appended to the
# chapter's transcript as steps 5c, 5d, 7e, 9b and 10b.
#
# What it makes: one Go program (19-02-goruntime/main.go), built twice with a
# golang image pinned by digest and run from scratch, so the two builds differ
# only in the "go" line of go.mod; both images are loaded into the cluster with
# kind load and removed at the end. One namespace, p19-02-goruntime, labelled
# restricted. Every Pod has the baseline from 01.01: no ServiceAccount token,
# non-root, RuntimeDefault seccomp, no privilege escalation, a read-only root
# filesystem and all capabilities dropped. The images are built here and loaded
# with imagePullPolicy Never, so they are named by tag; what they are built
# from (the golang image) is pinned by digest and docker checks it on pull.
# Step 7e runs one Pod that is killed for exceeding its memory limit on
# purpose, and says so where it happens.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $*" >&2; exit 1; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/security-lab/labs/19-02-goruntime"
[ -f "$SRC/main.go" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
KC=${ctx#kind-}
NS=p19-02-goruntime
IMG=p19-02-gorun
# golang:1.27.5-alpine3.25, the index digest. The Dockerfile pins the same one.
GOIMG=golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa
grep -q "$GOIMG" "$SRC/Dockerfile" || fail "the Dockerfile does not pin $GOIMG"
if kubectl get ns "$NS" >/dev/null 2>&1; then echo "refusing to run: namespace $NS already exists" >&2; exit 2; fi

work=$(mktemp -d) && cd "$work" || exit 1
SAMPLER=""
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  kubectl delete ns "$NS" --wait=false >/dev/null 2>&1
  docker rmi "$IMG:go124" "$IMG:go125" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# Sample the first node container's memory every few seconds, for the peak at the end.
NODE=$(docker ps --filter "name=^${KC}-control-plane$" --format '{{.Names}}' | head -1)
[ -n "$NODE" ] || fail "no node container named ${KC}-control-plane"
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); print v}'; sleep 4; done ) >"$work/mem.log" &
SAMPLER=$!

# A restricted Pod that runs the program. NAME TAG RESOURCES ENV ARGS: RESOURCES
# and ENV are YAML text, ARGS a YAML flow list.
mkpod() {
  cat >"$1.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NS
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $IMG:$2
      imagePullPolicy: Never
      args: $5
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
$3
      env:
$4
YAML
}
# Resources: a Guaranteed Pod with a 1 CPU limit, and a memory-only limit.
CPU1='        requests: {cpu: "1", memory: 64Mi}
        limits: {cpu: "1", memory: 64Mi}'
mem_res() { printf '        requests: {cpu: 100m, memory: %s}\n        limits: {memory: %s}' "$1" "$1"; }
NOENV='        []'
# Wait for a Pod to reach a phase, then print its log.
finish() { kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'="$2" "pod/$1" --timeout=180s >/dev/null && kubectl -n "$NS" logs "$1"; }

echo '## step 5c: one Go program, built twice in a pinned golang image, loaded into the cluster'
run <<'CMD'
kubectl create namespace "$NS" && kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
CMD
# Pull the pinned image first and quietly: docker verifies the digest, and a
# pull that fails stops the script before anything is built from it.
docker pull -q "$GOIMG" >/dev/null 2>&1 || fail "could not pull $GOIMG"
run <<'CMD'
docker run --rm --entrypoint go "$GOIMG" version
CMD
docker build -q --build-arg GOLINE=1.24 -t "$IMG:go124" "$SRC" >/dev/null 2>&1 || fail "docker build (go 1.24) failed"
docker build -q --build-arg GOLINE=1.25.0 -t "$IMG:go125" "$SRC" >/dev/null 2>&1 || fail "docker build (go 1.25.0) failed"
run <<'CMD'
docker build -q --build-arg GOLINE=1.24 -t "$IMG:go124" "$SRC" >/dev/null && docker build -q --build-arg GOLINE=1.25.0 -t "$IMG:go125" "$SRC" >/dev/null && docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' "$IMG" | sort
CMD
run <<'CMD'
kind load docker-image "$IMG:go124" "$IMG:go125" --name "$KC" >/dev/null 2>&1 && docker exec "$NODE" crictl images 2>/dev/null | awk -v i="$IMG" '$1 ~ i {print $1 ":" $2}' | sort
CMD
run <<'CMD'
for t in go124 go125; do docker run --rm "$IMG:$t" info | head -1; done
CMD

echo '## step 5d: GOMAXPROCS and throttling under a 1 CPU limit on a node with more CPUs'
mkpod spin-go124 go124 "$CPU1" "$NOENV" '["spin", "8"]'
mkpod spin-go125 go125 "$CPU1" "$NOENV" '["spin", "8"]'
mkpod spin-go124-env go124 "$CPU1" '        - name: GOMAXPROCS
          valueFrom:
            resourceFieldRef:
              resource: limits.cpu' '["spin", "8"]'
run <<'CMD'
cat spin-go124.yaml
CMD
run <<'CMD'
diff spin-go124.yaml spin-go125.yaml; diff spin-go124.yaml spin-go124-env.yaml
CMD
run <<'CMD'
kubectl get node -o jsonpath='{.items[0].metadata.name} {.items[0].status.capacity.cpu} CPUs{"\n"}'
CMD
# One Pod at a time, so the three runs do not compete for the node's CPUs.
for p in spin-go124 spin-go125 spin-go124-env; do
  kubectl apply -f "$p.yaml" >/dev/null 2>&1 || fail "could not create $p"
  case $p in
    spin-go124) echo '# Go 1.24 defaults: GOMAXPROCS is the number of CPUs of the node' ;;
    spin-go125) echo '# Go 1.25 defaults: GOMAXPROCS follows the CPU limit, but is never below 2' ;;
    spin-go124-env) echo '# Go 1.24 defaults with GOMAXPROCS from the CPU limit through the downward API' ;;
  esac
  echo "\$ kubectl -n $NS logs $p"
  finish "$p" Succeeded 2>&1
  echo
done
run <<'CMD'
kubectl -n "$NS" get pod spin-go124 -o jsonpath='{.status.qosClass}{"\n"}'
CMD
kubectl -n "$NS" delete pod spin-go124 spin-go125 spin-go124-env --wait=false >/dev/null 2>&1

echo '## step 7e: GOMEMLIMIT against a 64 MiB memory limit (the first Pod is killed on purpose)'
MEM64=$(mem_res 64Mi)
mkpod mem-nolimit go125 "$MEM64" "$NOENV" '["mem", "40", "6"]'
mkpod mem-gomemlimit go125 "$MEM64" '        - {name: GOMEMLIMIT, value: 52MiB}' '["mem", "40", "6"]'
mkpod mem-roomy go125 "$(mem_res 128Mi)" "$NOENV" '["mem", "40", "6"]'
run <<'CMD'
diff mem-nolimit.yaml mem-gomemlimit.yaml; diff mem-nolimit.yaml mem-roomy.yaml
CMD
kubectl apply -f mem-nolimit.yaml >/dev/null 2>&1 || fail "could not create mem-nolimit"
echo '# deliberate: 40 MiB of live data and 200 MiB of garbage a second, no GOMEMLIMIT, 64 MiB limit'
echo "\$ kubectl -n $NS logs mem-nolimit"
finish mem-nolimit Failed 2>&1
echo
run <<'CMD'
kubectl -n "$NS" get pod mem-nolimit -o jsonpath='{.status.containerStatuses[0].state.terminated.reason} exit code {.status.containerStatuses[0].state.terminated.exitCode}{"\n"}'
CMD
for p in mem-gomemlimit mem-roomy; do
  kubectl apply -f "$p.yaml" >/dev/null 2>&1 || fail "could not create $p"
  echo "\$ kubectl -n $NS logs $p"
  finish "$p" Succeeded 2>&1
  echo
done
run <<'CMD'
kubectl -n "$NS" get pod mem-nolimit mem-gomemlimit mem-roomy -o custom-columns=POD:.metadata.name,PHASE:.status.phase,REASON:.status.containerStatuses[0].state.terminated.reason
CMD

echo '## step 9b: footprint of the Go steps, measured'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' "$NODE"
CMD
run <<'CMD'
sort -n "$work/mem.log" | awk '{v[NR]=$1} END{printf "node container memory: peak %.0f MiB over %d samples\n", v[NR], NR}'
CMD
run <<'CMD'
cat /proc/pressure/memory
CMD

echo '## step 10b: cleanup of the Go steps'
run <<'CMD'
kubectl delete namespace "$NS" --wait=true
CMD
run <<'CMD'
docker rmi "$IMG:go124" "$IMG:go125"
CMD
run <<'CMD'
docker exec "$NODE" crictl rmi "docker.io/library/$IMG:go124" "docker.io/library/$IMG:go125"
CMD
