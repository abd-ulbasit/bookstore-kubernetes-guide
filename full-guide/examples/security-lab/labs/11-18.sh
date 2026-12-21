#!/usr/bin/env bash
# Chapter 11.18: a stateful operator, membership, quorum and upgrades. Tier A (kind).
#
# Part A needs no cluster. It installs a pinned Go toolchain, fetches envtest (a
# real kube-apiserver and etcd, no kubelet) with setup-envtest, and runs the
# tests of examples/etcd-operator: the planner on its own, then the controller
# against a real API server and an in-memory etcd (bootstrap, 3 to 5 to 3, a
# refused scale-down, a member whose volume is gone, the rolling upgrade with
# the leader last, and a new operator finishing what the old one started). Then
# the same planner tests with a planted bug (build tag "bug"): the quorum check
# counts members that are not answering as healthy.
#
# Part B makes its own one-node kind cluster, p11-18-etcd, builds the operator
# image, and runs the operator against real etcd (registry.k8s.io/etcd 3.6.18,
# upgraded to 3.7.0, both by digest) with mutual TLS: bootstrap of three
# members, 3 to 5 with a learner each, a scale-down refused while two members
# are down and carried out once they are back (member removed before its Pod),
# a member replaced after its volume is deleted, a PodDisruptionBudget sized by
# quorum, a drain held by it, deleted Pods that it does not stop, a refused
# upgrade of two minors, the rolling upgrade (leader last), a snapshot Job
# checked with etcdutl, and the operator killed while a learner is being added.
# It ends with the memory the cluster used. Steps that fail on purpose are
# labelled "deliberate".
#
# Run this ONLY on a machine you own. It never reaches a cloud account. The kind
# cluster is made and deleted by the script; its etcd has unsafe-no-fsync (the
# cluster is disposable; never set that on one whose data you need), and the
# PodSecurity admission config is that of
# examples/security-lab/kind/cluster-restricted-default.yaml. The namespace
# p11-18-etcd is labelled restricted; the operator image is FROM scratch and
# every Pod carries the section 1 baseline. The members' etcd runs with fsync on.
# The operator image is tagged etcd-operator:lab; the script refuses to start if
# that tag is already in the local Docker image store, and removes it on exit.
#
# Tools are downloaded at pinned releases and checked against SHA-256 (Go,
# kind); for envtest the script compares the index's SHA-512 for this host's
# tarball with a pin, and setup-envtest checks the tarball against the index.
# Hosts supported: linux-amd64 and darwin-arm64. Needs docker, kubectl, curl,
# jq and openssl.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

GO_V=1.26.12 KIND_V=v0.33.0 SETUP_ENVTEST_V=v0.25.3 ENVTEST_K8S=1.37.0
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
ETCD36=registry.k8s.io/etcd:3.6.18-0@sha256:476376559da943bafe3b507f7066837a7d8e056bac011e81ccea36b1629055e3
ETCD37=registry.k8s.io/etcd:3.7.0-0@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5
CLUSTER=p11-18-etcd NS=p11-18-etcd

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
EX="$REPO/full-guide/examples/etcd-operator"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] && [ -f "$EX/go.mod" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in kubectl curl jq openssl; do command -v $t >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^$CLUSTER-control-plane\$"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2
fi
if docker image inspect etcd-operator:lab >/dev/null 2>&1; then
  echo "refusing to run: the image etcd-operator:lab already exists here, and this script removes it on exit" >&2; exit 2
fi

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)  GO_SHA=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
                ENVTEST_SHA512=1d1c453633b72c161a5d5a886cde7ac850be1a2ac796a9e1d4ffacacc64868295bdd2d57aa66cd0c158f5ce510f5dfe3fbc61ac21bd3dcfb875bd70658aa663a ;;
  darwin-arm64) GO_SHA=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f
                ENVTEST_SHA512=fb38cfacdd71b5e97a4d4cceac861af5f55069cf783f0e49cf181bfc32eb3e557c2091a534dc5d38f1b92c5ba142bc1979f215a5385b3630ea6a661be6fa161b ;;
  *) echo "unsupported host $os-$arch (linux-amd64 and darwin-arm64 are pinned)" >&2; exit 2 ;;
esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin dl
export KUBECONFIG="$work/kubeconfig" PATH="$work/bin:$PATH"
export GOROOT="$work/go" GOPATH="$work/gopath" GOBIN="$work/bin" GOCACHE="$work/gocache" GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=https://proxy.golang.org
export PATH="$GOROOT/bin:$PATH"
made=0
cleanup() {
  if [ "$made" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  docker rmi etcd-operator:lab >/dev/null 2>&1
  cd / && chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"
}
trap cleanup EXIT

# fail MESSAGE: a silent check that does not hold stops the script here, before
# the artefact is used. The EXIT trap above still cleans up.
fail() { echo "FAILED: $*" >&2; exit 1; }

# fetch URL FILE SHA256: download, check, say so; a mismatch stops the script.
fetch() {
  curl -fsSL --retry 3 -o "$2" "$1" || { echo "download failed: $1" >&2; exit 2; }
  if [ "$(sha256_of "$2")" = "$3" ]; then echo "$(basename "$2"): sha256 ${3:0:16}... matches the pin"
  else echo "$(basename "$2"): CHECKSUM MISMATCH" >&2; exit 2; fi
}

echo '## step 1: tools, each at a pinned release and checked against its SHA-256'
fetch "https://go.dev/dl/go$GO_V.$os-$arch.tar.gz" dl/go.tgz "$GO_SHA"
tar -xzf dl/go.tgz -C "$work" && echo "go$GO_V unpacked"
if command -v kind >/dev/null 2>&1 && kind version 2>/dev/null | grep -q " $KIND_V "; then echo "kind $KIND_V is on the machine"
else fetch "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" bin/kind "$KIND_SHA"; chmod +x bin/kind; fi
echo
run <<'CMD'
go version; kind version; kubectl version --client | head -1
CMD
cp -R "$EX" src
run <<'CMD'
(cd src && go mod verify 2>&1 | grep -v '^go: downloading')
CMD
(cd src && go mod verify) >/dev/null 2>&1 || fail "go mod verify: a module does not match go.sum"

echo '## part A: the operator against a real API server (envtest), no cluster'
echo '## step 2: setup-envtest fetches the Kubernetes 1.37 control-plane binaries'
run <<'CMD'
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
CMD
index=$(curl -fsSL https://raw.githubusercontent.com/kubernetes-sigs/controller-tools/master/envtest-releases.yaml | awk -v f="envtest-v$ENVTEST_K8S-$os-$arch.tar.gz:" '$1==f{getline; print $2}')
if [ "$index" = "$ENVTEST_SHA512" ]; then echo "envtest-releases.yaml: the index lists SHA-512 ${index:0:16}... for envtest-v$ENVTEST_K8S-$os-$arch.tar.gz, the same as the pin"
else echo "envtest-releases.yaml: HASH MISMATCH" >&2; exit 2; fi
echo
export KUBEBUILDER_ASSETS=$(setup-envtest use "$ENVTEST_K8S" --bin-dir "$work/envtest" -p path 2>/dev/null)
[ -x "$KUBEBUILDER_ASSETS/kube-apiserver" ] || fail "setup-envtest did not leave a checked kube-apiserver at $KUBEBUILDER_ASSETS"
run <<'CMD'
"$KUBEBUILDER_ASSETS/kube-apiserver" --version
CMD

echo '## step 3: go vet, then the tests; the lines starting etcdop_test are what the controller did, in order'
run <<'CMD'
(cd src && go vet ./... 2>&1 | grep -v '^go: downloading'; echo "vet: done")
CMD
run <<'CMD'
(cd src && go test ./internal/etcdop/ -v -count=1 2>&1 | grep -E '^(--- |    etcdop_test|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^(FAIL\s+\S+)\s+[0-9.]+s$/\1/; s/etcdop_test.go:[0-9]+: //; s/^ok.*/ok (package)/' | cut -c1-220)
CMD

echo '## step 4 (deliberate): the planner with the planted bug, build tag bug; the unsafe scale-down is let through'
run <<'CMD'
(cd src && go test -tags bug ./internal/etcdop/ -run 'TestPlanScaleDownRefusal' -v -count=1 2>&1 | grep -E '^(--- |    etcdop_test|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^(FAIL\s+\S+)\s+[0-9.]+s$/\1/; s/etcdop_test.go:[0-9]+: //; s/^ok.*/ok (package)/' | cut -c1-230)
CMD

echo '## part B: a one-node kind cluster of this lab'"'"'s own'
cat > kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PSA
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
YAML
made=1
echo '## step 5: create the cluster and check the context'
echo "$ kind create cluster --config kind.yaml"
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
kubectl wait --for=condition=Ready nodes --all --timeout=300s 2>&1 | sed 's/^/  /'
NODE=$CLUSTER-control-plane
echo

echo '## step 6: build the operator image (FROM scratch, user 65532) and load it'
docker build -q -t etcd-operator:lab src >/dev/null && kind load docker-image etcd-operator:lab --name "$CLUSTER" >/dev/null 2>&1
run <<'CMD'
docker images etcd-operator --format '{{.Repository}}:{{.Tag}} {{.Size}}'
CMD

# Helpers for Part B. ec runs etcdctl inside the lowest-numbered running member
# Pod, which holds the client certificate in its environment. mem prints the
# member names from etcd's own member list; a member added as a learner and
# not yet started has no name there, so the name is read from its peer URL.
ec() {
  local p
  p=$(kubectl -n $NS get pods -l app.kubernetes.io/name=etcd -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | sort -V | head -1)
  [ -n "$p" ] || { echo "no running member pod" >&2; return 1; }
  kubectl -n $NS exec "$p" -c etcd -- etcdctl "$@" 2>&1 | grep -v '^{"level"'
  return "${PIPESTATUS[0]}"
}
mem() { ec member list -w json | jq -r '[.members[] | ((.peerURLs[0] | capture("//(?<n>[^.]+)").n) + (if .isLearner then "(learner)" else "" end))] | sort_by(sub("[(].*";"") | sub("^[a-z]+-";"") | tonumber) | join(" ")'; }
diag() { { echo "--- diagnostics"; kubectl -n $NS get pods,etcdcluster -o wide; kubectl -n $NS logs -l app=etcd-operator --tail=15 | cut -c1-400; kubectl -n $NS logs etcd-0 -c etcd --tail=12 | cut -c1-400; kubectl -n $NS describe pod etcd-0 | tail -15; kubectl -n $NS get events --sort-by=.lastTimestamp | tail -12; } >&2; }
# wait_until DESCRIPTION SECONDS CONDITION: poll a shell condition once a second.
wait_until() {
  local d=$1 t=$2 c=$3 i=0
  while [ $i -lt "$t" ]; do eval "$c" >/dev/null 2>&1 && { echo "$d: reached after about $i second(s)"; return 0; }; sleep 1; i=$((i+1)); done
  echo "$d: NOT reached in ${t}s"; diag; return 1
}
# idle N: the operator has nothing in progress and N voting members answer.
idle() { [ -z "$(kubectl -n $NS get etcdcluster etcd -o jsonpath='{.status.step}' 2>/dev/null)" ] && [ "$(kubectl -n $NS get etcdcluster etcd -o json 2>/dev/null | jq '[.status.members[]? | select(.healthy and (.learner | not))] | length')" = "$1" ]; }
# watch_members SECONDS STOP: print the member list each time it changes.
watch_members() {
  local t=$1 stop=$2 i=0 last="" cur
  while [ $i -lt "$t" ]; do
    cur=$(mem 2>/dev/null); [ -n "$cur" ] && [ "$cur" != "$last" ] && { echo "member list: $cur"; last=$cur; }
    eval "$stop" >/dev/null 2>&1 && break; sleep 1; i=$((i+1))
  done
}
# oplog prints the operator's steps (its "action" log lines), oldest first;
# oplog_new prints the ones since the last call.
OPN=0
oplog() { kubectl -n $NS logs -l app=etcd-operator --tail=-1 2>/dev/null | jq -Rr 'fromjson? | select(.action != null) | "\(.action) \(.member)"'; }
oplog_new() { local all n; all=$(oplog); n=$(printf '%s' "$all" | grep -c ''); printf '%s\n' "$all" | tail -n +$((OPN+1)); OPN=$n; }
getc() { kubectl -n $NS get etcdcluster etcd "$@"; }
mt() { ec member list -w table | grep -v '^+' | cut -d'|' -f2-4,7; }
# gone_id ID: no member of the list has this member ID.
gone_id() { ! ec member list -w json 2>/dev/null | jq -e --arg id "$1" '.members[] | select((.ID | tostring) == $id)' >/dev/null 2>&1; }
health_table() { ec endpoint status --cluster -w json | jq -r '.[] | [(.Endpoint | capture("//(?<n>[^.]+)").n), .Status.version, (if .Status.leader == .Status.header.member_id then "leader" else "follower" end), (if .Status.isLearner then "learner" else "voting" end)] | @tsv' | sort -V; }

echo '## step 7: the CRD, the operator and its Role, and the certificate pair of the lab'
run <<'CMD'
kubectl apply -f src/deploy/crd.yaml
kubectl apply -f src/deploy/operator.yaml
CMD
run <<'CMD'
kubectl get ns p11-18-etcd -o jsonpath='{.metadata.labels}{"\n"}'
kubectl -n p11-18-etcd get networkpolicy
CMD
# One CA, and one certificate that is both the members' server and peer
# certificate and the operator's client certificate. In production cert-manager
# would issue one per member; the lab keeps one, valid for two days, and the
# members start with --peer-skip-client-san-verification because etcd checks a
# peer's certificate names against the address the peer connects from, and a
# wildcard name cannot match a Pod IP.
run <<'CMD'
openssl ecparam -name prime256v1 -genkey -noout -out ca.key && openssl req -x509 -new -key ca.key -sha256 -days 2 -subj "/CN=p11-18-etcd-ca" -out ca.crt
openssl ecparam -name prime256v1 -genkey -noout -out tls.key
openssl req -new -key tls.key -subj "/CN=p11-18-etcd" -out tls.csr
printf 'subjectAltName=DNS:*.etcd.p11-18-etcd.svc,DNS:etcd-client.p11-18-etcd.svc,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' > ext.cnf
openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 -extfile ext.cnf -out tls.crt 2>&1 | sed 's/^Certificate request self-signature ok/csr ok/'
openssl x509 -in tls.crt -noout -ext subjectAltName,extendedKeyUsage 2>&1
kubectl -n p11-18-etcd create secret generic etcd-tls --from-file=ca.crt --from-file=tls.crt --from-file=tls.key
CMD
run <<'CMD'
kubectl -n p11-18-etcd rollout status deploy/etcd-operator --timeout=180s
kubectl auth can-i get secrets -n p11-18-etcd --as=system:serviceaccount:p11-18-etcd:etcd-operator
kubectl auth can-i delete pods -n p11-18-etcd --as=system:serviceaccount:p11-18-etcd:etcd-operator
kubectl auth can-i create pods -n kube-system --as=system:serviceaccount:p11-18-etcd:etcd-operator
CMD

echo '## step 8: an EtcdCluster of three members, bootstrapped from a static initial cluster'
echo '# ec runs etcdctl in the lowest-numbered running member Pod (kubectl exec POD -c etcd -- etcdctl ARGS); mem prints the member names from etcd'"'"'s member list'
run <<CMD
kubectl -n $NS apply -f - <<'YAML'
apiVersion: etcd.lab.bookstore.example/v1alpha1
kind: EtcdCluster
metadata:
  name: etcd
  namespace: $NS
spec:
  replicas: 3
  image: $ETCD36
  version: 3.6.18
  storageSize: 256Mi
  tlsSecret: etcd-tls
  backup:
    schedule: "17 3 * * *"
YAML
CMD
wait_until "three voting members answer" 240 'idle 3' || fail "the cluster did not bootstrap"
oplog_new >/dev/null
run <<'CMD'
kubectl -n p11-18-etcd get etcdcluster etcd
kubectl -n p11-18-etcd get pods -o wide --no-headers | awk '{print $1, $2, $3}'
mt
health_table
CMD
run <<'CMD'
kubectl -n p11-18-etcd get pod etcd-0 -o jsonpath='{.spec.containers[0].args}' | jq -r '.[] | select(startswith("--initial-cluster") or startswith("--name"))'
CMD
run <<'CMD'
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -c '.status | {bootstrapped, nextMember, leader: (.leader | length > 0), members: [.members[] | [.name, .healthy, (.leader // false), .version]]}'
CMD
run <<'CMD'
ec put /bookstore/orders/1 paid && ec get /bookstore/orders/1
CMD
echo '## step 8b (deliberate): a Pod in the namespace that holds the CA but no client certificate is refused by the members'
run <<CMD
kubectl -n $NS apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: etcd-noclient
  namespace: $NS
spec:
  serviceAccountName: etcd-member
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: etcdctl
      image: $ETCD36
      command: ["etcdctl", "--endpoints=https://etcd-client.$NS.svc:2379", "--cacert=/pki/ca.crt", "--command-timeout=8s", "member", "list"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - {name: pki, mountPath: /pki, readOnly: true}
  volumes:
    - name: pki
      secret:
        secretName: etcd-tls
        items:
          - {key: ca.crt, path: ca.crt}
YAML
CMD
wait_until "the Pod has failed" 90 '[ "$(kubectl -n $NS get pod etcd-noclient -o jsonpath="{.status.phase}")" = Failed ]'
run <<'CMD'
kubectl -n p11-18-etcd logs etcd-noclient | grep -v '^{' | head -2
kubectl -n p11-18-etcd logs etcd-noclient | jq -rR 'fromjson? | .error // empty' | sed -E 's/.*(remote error: tls: [a-z ]+).*/\1/' | sort -u | head -2
kubectl -n p11-18-etcd delete pod etcd-noclient --wait=false
CMD

echo '## step 9: scale 3 to 5; one member at a time, each added as a learner and promoted before the next'
run <<'CMD'
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":5}}'
CMD
watch_members 240 'idle 5'
wait_until "five voting members answer" 60 'idle 5'
wait_until "the five Pods are Ready" 90 'kubectl -n $NS wait --for=condition=Ready pod -l app.kubernetes.io/name=etcd --timeout=1s'
run <<'CMD'
oplog_new
mt
kubectl -n p11-18-etcd get pdb etcd
ec get /bookstore/orders/1
CMD
echo '## step 9b (deliberate): an even replica count is refused by the CRD'
run <<'CMD'
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":4}}'
CMD

echo '## step 10: two members break, and a scale-down to 3 is asked for'
echo '# a bad image is set by hand on two Pods; their members stop answering, their Pods still exist'
run <<'CMD'
kubectl -n p11-18-etcd set image pod/etcd-1 etcd=registry.invalid/etcd:none
kubectl -n p11-18-etcd set image pod/etcd-2 etcd=registry.invalid/etcd:none
CMD
wait_until "three of five members answer" 120 '[ "$(kubectl -n $NS get etcdcluster etcd -o json | jq "[.status.members[] | select(.healthy)] | length")" = 3 ]'
OPN=$(oplog | grep -c '')
run <<'CMD'
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":3}}'
CMD
wait_until "the operator refuses" 90 '[ "$(kubectl -n $NS get etcdcluster etcd -o jsonpath="{.status.conditions[?(@.type==\"Blocked\")].status}")" = True ]'
run <<'CMD'
kubectl -n p11-18-etcd get etcdcluster etcd
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -r '.status.conditions[] | select(.type == "Blocked" or .type == "Available") | "\(.type)=\(.status) reason=\(.reason): \(.message)"'
kubectl -n p11-18-etcd get pods --no-headers | awk '{print $1, $2, $3}'
ec member list -w json | jq -r '.members | length | "members in etcd: \(.)"'
CMD
sleep 10
echo '# the operator took no step while it refused:'
run <<'CMD'
oplog_new
CMD
echo '## step 10b: the two Pods are repaired by hand; the same request then goes through'
run <<CMD
kubectl -n $NS set image pod/etcd-1 etcd=$ETCD36
kubectl -n $NS set image pod/etcd-2 etcd=$ETCD36
CMD
wait_until "three voting members answer, nothing in progress" 300 'idle 3' || fail "the scale-down did not finish"
run <<'CMD'
oplog_new
mem
kubectl -n p11-18-etcd get pods,pvc --no-headers | awk '{print $1, $2}'
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -r '.status.conditions[] | select(.type == "Blocked") | "\(.type)=\(.status) reason=\(.reason)"'
kubectl -n p11-18-etcd get pdb etcd
CMD

echo '## step 11: a member whose volume is gone is replaced, never given the old data directory under a new ID'
victim=$(health_table | awk '$3 == "follower" {print $1}' | tail -1)
echo "the member to lose: $victim (a follower; which members are left after step 10b depends on who leads)"
run <<'CMD'
mt
CMD
before=$(ec member list -w json | jq -r --arg n "$victim" '.members[] | select(.name == $n) | .ID')
run <<CMD
kubectl -n $NS delete pvc data-$victim --wait=false
kubectl -n $NS delete pod $victim --wait=false
CMD
watch_members 240 "idle 3 && gone_id $before"
wait_until "the old member is gone and three voting members answer" 240 "idle 3 && gone_id $before"
run <<'CMD'
oplog_new
mt
kubectl -n p11-18-etcd get pods,pvc --no-headers | awk '{print $1, $2}'
ec get /bookstore/orders/1
CMD
gone_id "$before" && echo "the old member ID is not in the member list any more"

echo '## step 12: the PodDisruptionBudget is sized by quorum, so a drain is held after one eviction'
run <<'CMD'
kubectl -n p11-18-etcd get pdb etcd -o jsonpath='{"minAvailable="}{.spec.minAvailable}{" unhealthyPodEvictionPolicy="}{.spec.unhealthyPodEvictionPolicy}{" disruptionsAllowed="}{.status.disruptionsAllowed}{"\n"}'
CMD
echo '# deliberate: kubectl drain evicts through the Eviction API; the first eviction is allowed, the others are refused until the member is back'
run <<CMD
kubectl drain $NODE --pod-selector=app.kubernetes.io/name=etcd --ignore-daemonsets --delete-emptydir-data --timeout=40s 2>&1 | grep -E '^(node/.* cordoned|evicting pod |pod/.* evicted|error when evicting pods.*violate)' | sed -E 's/^error when evicting pods\/"([a-z0-9-]+)".*(Cannot evict pod as it would violate the pod.s disruption budget\.).*/refused: \1: \2/' | sort -u
CMD
run <<'CMD'
kubectl -n p11-18-etcd get pods --no-headers | awk '{print $1, $2, $3}'
CMD
run <<CMD
kubectl uncordon $NODE
CMD
wait_until "three voting members answer, nothing in progress" 180 'idle 3'
echo '# what a PodDisruptionBudget does not stop: deleting Pods directly does not ask it'
two=$(kubectl -n $NS get pods -l app.kubernetes.io/name=etcd -o name | sort -V | head -2 | sed "s#pod/##" | tr "\n" " ")
run <<CMD
kubectl -n $NS delete pod $two --wait=false
CMD
wait_until "quorum reported lost" 40 '[ "$(kubectl -n $NS get etcdcluster etcd -o jsonpath="{.status.conditions[?(@.type==\"Available\")].status}")" = False ]'
wait_until "three voting members answer again, from the same volumes" 240 'idle 3'
run <<'CMD'
kubectl -n p11-18-etcd get pods,pvc --no-headers | awk '{print $1, $2}'
ec get /bookstore/orders/1
CMD

echo '## step 13: a rolling upgrade from 3.6.18 to 3.7.0; two minors in one step are refused first'
leader=$(health_table | awk '$3 == "leader" {print $1}')
echo "the leader before the upgrade: $leader"
OPN=$(oplog | grep -c '')
run <<CMD
kubectl -n $NS patch etcdcluster etcd --type=merge -p '{"spec":{"image":"$ETCD37","version":"3.8.0"}}'
CMD
wait_until "the operator refuses" 60 '[ "$(kubectl -n $NS get etcdcluster etcd -o jsonpath="{.status.conditions[?(@.type==\"Blocked\")].reason}")" = UpgradeUnsupported ]'
run <<'CMD'
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -r '.status.conditions[] | select(.type == "Blocked") | "\(.type)=\(.status) reason=\(.reason): \(.message)"'
kubectl -n p11-18-etcd get pods -o json | jq -r '.items[] | "\(.metadata.name) \(.spec.containers[0].image | sub("@.*"; ""))"'
CMD
echo '# deliberate refusal over; the version is corrected to the one the image runs'
run <<'CMD'
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"version":"3.7.0"}}'
CMD
wait_until "every member on 3.7.0, nothing in progress" 420 'idle 3 && [ "$(health_table | awk "\$2 != \"3.7.0\"" | wc -l)" = 0 ]' || fail "the upgrade did not finish"
run <<'CMD'
oplog_new
health_table
kubectl -n p11-18-etcd get pods -o json | jq -r '.items[] | "\(.metadata.name) \(.spec.containers[0].image | sub("@.*"; "")) restarts=\(.status.containerStatuses[0].restartCount)"'
ec get /bookstore/orders/1
CMD

echo '## step 14: a snapshot Job, from the CronJob the operator owns, read back with etcdutl'
run <<'CMD'
kubectl -n p11-18-etcd get cronjob etcd-backup
kubectl -n p11-18-etcd create job etcd-backup-manual --from=cronjob/etcd-backup
kubectl -n p11-18-etcd wait --for=condition=complete job/etcd-backup-manual --timeout=180s
CMD
run <<'CMD'
kubectl -n p11-18-etcd logs job/etcd-backup-manual -c verify
kubectl -n p11-18-etcd get pvc etcd-backup --no-headers | awk '{print $1, $2}'
CMD

echo '## step 15: the operator is killed while a learner is being added, and a new one finishes the scale-up'
OPN=$(oplog | grep -c '')
run <<'CMD'
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":5}}'
CMD
wait_until "a learner is in the member list" 120 '[ "$(ec member list -w json | jq "[.members[] | select(.isLearner)] | length")" = 1 ]'
oplog_old=$(oplog)
run <<'CMD'
mem
kubectl -n p11-18-etcd get pods --no-headers | awk '{print $1, $2, $3}'
kubectl -n p11-18-etcd delete pod -l app=etcd-operator --grace-period=0 --force 2>&1 | grep -v Warning
CMD
wait_until "a new operator Pod is running" 90 '[ "$(kubectl -n $NS get pods -l app=etcd-operator --field-selector=status.phase=Running --no-headers | wc -l)" = 1 ]'
wait_until "five voting members answer, nothing in progress" 300 'idle 5' || fail "the scale-up did not finish after the restart"
echo '# the first operator'"'"'s steps, then the new one'"'"'s; each member was added once'
run <<CMD
printf '%s\n' "\$oplog_old" | tail -n +$((OPN+1))
echo '--- the operator Pod was replaced here ---'
oplog
CMD
run <<'CMD'
mem
kubectl -n p11-18-etcd get etcdcluster etcd
ec get /bookstore/orders/1
CMD

echo '## step 16: the footprint of the cluster at five members'
run <<CMD
docker stats --no-stream --format 'node container: {{.MemUsage}} (memory), {{.CPUPerc}} (cpu)' $NODE
docker exec $NODE crictl stats --label io.kubernetes.pod.namespace=$NS | awk 'NR == 1 {print "NAME MEM"} \$2 == "etcd" || \$2 == "manager" {print \$2, \$4}'
cat /proc/pressure/memory
CMD

echo '## step 17: clean up'
kind delete cluster --name "$CLUSTER" 2>&1 | grep -E 'Deleted|Deleting'
made=0
docker rmi etcd-operator:lab >/dev/null 2>&1 && echo "removed the image etcd-operator:lab"
echo "done"
