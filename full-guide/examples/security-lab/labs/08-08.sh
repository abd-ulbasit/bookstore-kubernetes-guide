#!/usr/bin/env bash
# Chapter 08.08: automation scripts that are safe to run. Tier A (kind).
#
# Part A needs no cluster. It downloads shellcheck v0.12.0 and bats-core v1.14.0 and
# checks each against a pinned checksum or commit, installs the Python packages
# from a hash-pinned requirements file, then runs the chapter's scripts under
# examples/ops-scripts: the set -e pitfalls, shellcheck on a deliberately poor
# script and on its fixed form, the bats tests, a planted bug that a test
# catches, the pytest suite (the Kubernetes API faked at the client boundary), a
# planted Python bug, and an S3 sweep against moto, which serves S3 inside the
# Python process. Nothing in Part A reaches an AWS account.
#
# Part B runs only against a kind cluster you own: the kubectl context must start
# with kind-. It builds the job cleaner image, loads it into the node, creates
# four p08-08-* namespaces (all labelled restricted), a ServiceAccount, a
# ClusterRole that only lists namespaces, and one Role and RoleBinding per
# labelled namespace. It then runs the cleaner as a CronJob's Job twice, first
# as a dry run and then for real, checks the Role with kubectl auth can-i, shows
# one refused delete and one deliberate delete that orphans Pods, and runs the
# server-side apply script. It deletes everything it created. The kubeadm patch
# that turns etcd fsync off belongs to the lab cluster of the harness, which is
# disposable.
#
# The script builds one image with Docker and loads it into the node. A kind node
# is a container on the machine that runs kind. Nothing here reaches a cloud.
#
# PART=A runs Part A alone and exits after step 12. It needs no docker, kubectl,
# jq or kind, only git, curl, tar, xz and python3. The default runs both parts.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
# The command runs in a subshell, so a cd or a variable in one step does not leak into the next.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; ( eval "$cmd" ) 2>&1; echo; }
FAILS=0
expect() { # expect LABEL CMD: one line, ok or FAILED
  if eval "$2" >/dev/null 2>&1; then echo "check ok: $1"; else echo "check FAILED: $1"; FAILS=$((FAILS + 1)); fi
}
fail() { echo "FAILED: $*"; exit 1; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
OPS="$REPO/full-guide/examples/ops-scripts"
[ -f "$OPS/python/kube_ops.py" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
PART=${PART:-all}
case "$PART" in
  A)   NEEDS="git curl tar xz python3" ;;
  all) NEEDS="kubectl kind jq docker git curl tar xz python3" ;;
  *)   echo "PART must be A or all, not '$PART'" >&2; exit 2 ;;
esac
for t in $NEEDS; do command -v "$t" >/dev/null 2>&1 || { echo "needs $t" >&2; exit 2; }; done
if [ "$PART" = all ]; then
  docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
  case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
  case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
fi

IMG=p08-08-job-cleaner:1
NS_ALL="p08-08-ops p08-08-a p08-08-b p08-08-other"
export PYTHONDONTWRITEBYTECODE=1

work=$(mktemp -d) && cd "$work" || exit 1
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    # shellcheck disable=SC2086  # NS_ALL is a list of names without spaces
    kubectl delete ns $NS_ALL --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete clusterrolebinding p08-08-job-cleaner-namespaces --ignore-not-found >/dev/null 2>&1
    kubectl delete clusterrole p08-08-job-cleaner-namespaces --ignore-not-found >/dev/null 2>&1
  fi
  [ -z "${SAMPLER:-}" ] || kill "$SAMPLER" 2>/dev/null
  docker image rm "$IMG" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
START=$(date +%s)

# ---- Part A: no cluster ----------------------------------------------------
echo '## part A: the tools, each at a pinned release'

# A checksum that does not match stops the script before the file is used.
if command -v sha256sum >/dev/null 2>&1; then
  sha256_of() { sha256sum "$1" | cut -d' ' -f1; }
else
  sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi

SC_VERSION=v0.12.0
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  SC_FILE=shellcheck-$SC_VERSION.linux.x86_64.tar.xz;  SC_SHA=28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754 ;;
  Linux-aarch64) SC_FILE=shellcheck-$SC_VERSION.linux.aarch64.tar.xz; SC_SHA=ce1d8583a588c1065afc6808ee2d80746d463228323281e625300b3c5df35491 ;;
  Darwin-arm64)  SC_FILE=shellcheck-$SC_VERSION.darwin.aarch64.tar.xz; SC_SHA=4ea9ce683eb2a3350fb87940161b0c2c15e5d98dff3f410860401c9c9664c11a ;;
  Darwin-x86_64) SC_FILE=shellcheck-$SC_VERSION.darwin.x86_64.tar.xz; SC_SHA=31b90f7479ff233e612e5a30b8120bd16194bc7453e9dfdbec40328ad791850a ;;
  *) echo "no pinned shellcheck for $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac
BATS_TAG=v1.14.0
BATS_COMMIT=eb7f42f8d608ac693d7a4b67474f6714ea68cfc5
mkdir -p tools/bin dl

echo '## step 1: shellcheck, downloaded and checked against the checksum GitHub publishes for the asset'
curl -fsSL -o "dl/$SC_FILE" "https://github.com/koalaman/shellcheck/releases/download/$SC_VERSION/$SC_FILE" || fail "shellcheck did not download"
run <<'CMD'
echo "$SC_SHA  $SC_FILE" > dl/sha256.txt && (cd dl && { sha256sum -c sha256.txt 2>/dev/null || shasum -a 256 -c sha256.txt; })
CMD
[ "$(sha256_of "dl/$SC_FILE")" = "$SC_SHA" ] || { rm -f "dl/$SC_FILE"; fail "shellcheck checksum mismatch"; }
tar -xf "dl/$SC_FILE" -C dl || fail "shellcheck did not unpack"
cp "dl/shellcheck-$SC_VERSION/shellcheck" tools/bin/shellcheck || fail "shellcheck was not in the archive"
export PATH="$work/tools/bin:$PATH"
run <<'CMD'
shellcheck --version | sed -n 1,2p
CMD

echo '## step 2: bats-core, cloned at its tag and checked against the commit it must be'
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$BATS_TAG" https://github.com/bats-core/bats-core bats-src || fail "bats did not clone"
run <<'CMD'
git -C bats-src rev-parse HEAD
CMD
[ "$(git -C bats-src rev-parse HEAD)" = "$BATS_COMMIT" ] || { rm -rf bats-src; fail "bats commit mismatch"; }
bats-src/install.sh "$work/tools" >/dev/null 2>&1 || fail "bats did not install"
run <<'CMD'
bats --version
CMD

echo '## step 3: the Python packages, installed only if every file matches its hash'
python3 -m venv venv || fail "no venv"
run <<'CMD'
python3 --version && ./venv/bin/pip install --quiet --disable-pip-version-check --require-hashes -r "$OPS/python/requirements.txt" && ./venv/bin/pip list 2>/dev/null | grep -E '^(kubernetes|boto3|moto|pytest) '
CMD
./venv/bin/python -c 'import kubernetes, boto3, moto, pytest' 2>/dev/null || fail "the Python packages did not install against their hashes"
export PATH="$work/venv/bin:$PATH"

echo '## part A, bash: where set -e does not help, and what shellcheck finds'
echo '## step 4: nine cases of set -e'
run <<'CMD'
bash "$OPS/bash/pitfalls.sh"
CMD

echo '## step 5: word splitting, the bug behind most of the findings below'
run <<'CMD'
f="old file.log"; printf '[%s]' $f; echo; printf '[%s]' "$f"; echo
CMD

echo '## step 6: shellcheck on the deliberately poor script'
run <<'CMD'
cd "$OPS/bash" && shellcheck -f gcc archive-poor.sh
CMD
run <<'CMD'
cd "$OPS/bash" && shellcheck -f gcc archive-poor.sh | grep -o 'SC[0-9]*' | sort | uniq -c | sort -rn
CMD

echo '## step 7: the same job after the fixes'
run <<'CMD'
cd "$OPS/bash" && shellcheck archive-old.sh pitfalls.sh; echo "shellcheck exit=$?"
CMD

echo '## step 8: the bats tests, including the dry-run path'
run <<'CMD'
bats "$OPS/bash/test"
CMD

echo '## step 9 (deliberate): a destructive step that skips act, caught by the dry-run test'
cp -R "$OPS/bash" bug-bash
# shellcheck disable=SC2016  # the pattern is a literal, not an expansion
sed -i.bak 's/^  act rm -- "\$file"$/  rm -- "$file"/' bug-bash/archive-old.sh && rm bug-bash/archive-old.sh.bak
run <<'CMD'
diff "$OPS/bash/archive-old.sh" bug-bash/archive-old.sh; bats bug-bash/test 2>&1 | grep -E '^(not ok|ok|#)' | head -11
CMD

echo '## part A, Python: the client patterns with the API faked at the client boundary'
echo '## step 10: pytest, 24 tests, no cluster and no network'
run <<'CMD'
python -m pytest -q -p no:cacheprovider "$OPS/python/tests"
CMD

echo '## step 11 (deliberate): a planted bug, the Job that is still running counts as finished'
cp -R "$OPS/python" bug-py
sed -i.bak '/^def finished_at/,/^$/ s/    return None/    return job.metadata.creation_timestamp/' bug-py/clean_jobs.py && rm bug-py/clean_jobs.py.bak
run <<'CMD'
diff "$OPS/python/clean_jobs.py" bug-py/clean_jobs.py; python -m pytest -q -p no:cacheprovider bug-py/tests 2>&1 | grep -E '^(FAILED|[0-9]+ (passed|failed))' | cut -c1-110
CMD

echo '## part A, cloud API offline: boto3 against moto, in this process'
echo '## step 12: the S3 sweep in each mode, a throttled listing, and where moto is not AWS'
run <<'CMD'
cd "$OPS/python" && python demo_s3.py
CMD

if [ "$PART" = A ]; then
  echo '## done (part A only)'
  echo "failed checks: $FAILS"
  [ -n "${LAB_SUMMARY:-}" ] && echo "08-08: $FAILS failed check(s)" >> "$LAB_SUMMARY"
  [ "$FAILS" -eq 0 ]
  exit $?
fi

# ---- Part B: a kind cluster ------------------------------------------------
echo '## part B: the cleaner as a CronJob on a kind cluster you own'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: the kubectl context is '$ctx', not a kind cluster" >&2; exit 2 ;; esac
export CLUSTER=${ctx#kind-}  # read by the commands the run helper evaluates
have_cluster=1
# Sample the node container's memory every few seconds, for the peak in step 31.
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
export NODE
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null; sleep 4; done ) >"$work/samples.txt" 2>/dev/null &
SAMPLER=$!
# Wait for namespaces left terminating by an earlier run (up to 300 seconds).
for _ in $(seq 1 60); do
  # shellcheck disable=SC2086
  [ "$(kubectl get ns $NS_ALL --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && break
  sleep 5
done

echo '## step 13: four namespaces at restricted; two of them opt in to the cleaner by label'
cat >namespaces.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-ops
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-a
  labels:
    ops.bookstore.example/job-cleaner: enabled
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-b
  labels:
    ops.bookstore.example/job-cleaner: enabled
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-other
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
run <<'CMD'
kubectl apply -f namespaces.yaml && kubectl get ns -L ops.bookstore.example/job-cleaner p08-08-ops p08-08-a p08-08-b p08-08-other
CMD

echo '## step 14: default-deny in every namespace, and one allow: the cleaner may reach the API server'
API_IP=$(kubectl get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
[ -n "$API_IP" ] || fail "no API server address"
for n in $NS_ALL; do
  cat >>netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $n}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
YAML
done
cat >>netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-api-server, namespace: p08-08-ops}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: job-cleaner}}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: "$API_IP/32"}}]
      ports: [{port: 6443, protocol: TCP}]
YAML
run <<'CMD'
kubectl apply -f netpol.yaml
CMD

echo '## step 15: build the cleaner image from hash-pinned requirements and load it into the node'
run <<'CMD'
docker build -q -t "$IMG" "$OPS/python" >/dev/null && echo "built $IMG"
CMD
docker image inspect "$IMG" >/dev/null 2>&1 || fail "the image did not build"
run <<'CMD'
kind load docker-image "$IMG" --name "$CLUSTER" 2>&1 | grep -c 'Image:'; docker image inspect "$IMG" --format 'user={{.Config.User}}'
CMD
docker exec "$NODE" crictl images 2>/dev/null | grep -q 'p08-08-job-cleaner' || fail "the image is not in the node: kind load did not load it"

echo '## step 16: six finished or running Jobs, one in a namespace the cleaner must not touch'
# One restricted Pod per Job. The fourth argument marks a Job to keep.
job_yaml() { # NAME NAMESPACE COMMAND [KEEP]
  sed -e "s|name-placeholder|$1|" -e "s|namespace-placeholder|$2|" -e "s|command-placeholder|$3|" -e "s|keep-placeholder|${4:-false}|" <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: name-placeholder
  namespace: namespace-placeholder
  labels: {ops.bookstore.example/keep: "keep-placeholder"}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: work
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
          command: ["sh", "-c", "command-placeholder"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
{
  job_yaml old-1 p08-08-a 'echo done'; echo ---
  job_yaml old-2 p08-08-a 'echo done'; echo ---
  job_yaml keep-1 p08-08-a 'echo done' true; echo ---
  job_yaml running-1 p08-08-a 'sleep 600'; echo ---
  job_yaml old-3 p08-08-b 'echo done'; echo ---
  job_yaml old-4 p08-08-other 'echo done'
} > jobs.yaml
run <<'CMD'
kubectl apply -f jobs.yaml
CMD
run <<'CMD'
for spec in old-1:p08-08-a old-2:p08-08-a keep-1:p08-08-a old-3:p08-08-b old-4:p08-08-other; do
  kubectl wait --for=condition=complete "job/${spec%%:*}" -n "${spec##*:}" --timeout=180s
done
CMD
# The wait above stops nothing, so check that five Jobs succeeded.
[ "$(kubectl get jobs -A -l ops.bookstore.example/keep -o jsonpath='{range .items[*]}{.status.succeeded}{end}')" = 11111 ] || fail "the five finished Jobs did not all complete"
OLD_DONE=$(date +%s)
run <<'CMD'
kubectl get jobs -A -l ops.bookstore.example/keep --no-headers -o custom-columns=NAMESPACE:.metadata.namespace,JOB:.metadata.name,SUCCEEDED:.status.succeeded,ACTIVE:.status.active
CMD

echo '## step 17: the identity: a ServiceAccount, a cluster-wide read of namespace names, and a Role per labelled namespace'
cat >rbac.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: job-cleaner, namespace: p08-08-ops}
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p08-08-job-cleaner-namespaces}
rules:
  - apiGroups: [""]
    resources: ["namespaces"]
    verbs: ["list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p08-08-job-cleaner-namespaces}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p08-08-job-cleaner-namespaces}
subjects: [{kind: ServiceAccount, name: job-cleaner, namespace: p08-08-ops}]
YAML
for n in p08-08-a p08-08-b; do
  cat >>rbac.yaml <<YAML
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: job-cleaner, namespace: $n}
rules:
  - apiGroups: ["batch"]
    resources: ["jobs"]
    verbs: ["list", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: job-cleaner, namespace: $n}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: job-cleaner}
subjects: [{kind: ServiceAccount, name: job-cleaner, namespace: p08-08-ops}]
YAML
done
run <<'CMD'
kubectl apply -f rbac.yaml
CMD

echo '## step 18: what the identity may and may not do, asked with kubectl auth can-i'
WHO=system:serviceaccount:p08-08-ops:job-cleaner
run <<'CMD'
for q in "list jobs -n p08-08-a" "delete jobs -n p08-08-a" "delete jobs -n p08-08-b" "delete jobs -n p08-08-other" "delete jobs -n p08-08-ops" "create jobs -n p08-08-a" "delete pods -n p08-08-a" "get secrets -n p08-08-a" "list namespaces"; do printf '%-34s ' "$q"; kubectl auth can-i $q --as=$WHO 2>/dev/null; done
CMD
expect 'the cleaner may delete Jobs in a labelled namespace' "kubectl auth can-i delete jobs -n p08-08-a --as=$WHO"
expect 'the cleaner may not delete Jobs in an unlabelled namespace' "! kubectl auth can-i delete jobs -n p08-08-other --as=$WHO"
expect 'the cleaner may not delete Pods or read Secrets' "! kubectl auth can-i delete pods -n p08-08-a --as=$WHO && ! kubectl auth can-i get secrets -n p08-08-a --as=$WHO"

echo '## step 19 (deliberate): a delete outside its namespaces, sent as the cleaner, is refused'
run <<'CMD'
kubectl delete job old-4 -n p08-08-other --as=$WHO; kubectl get job old-4 -n p08-08-other --no-headers -o custom-columns=JOB:.metadata.name
CMD

echo '## step 20: the CronJob, first with --dry-run'
cat >cronjob.yaml <<YAML
apiVersion: batch/v1
kind: CronJob
metadata:
  name: job-cleaner
  namespace: p08-08-ops
  labels: {app.kubernetes.io/name: job-cleaner}
spec:
  schedule: "17 3 * * *"
  timeZone: Etc/UTC
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 300
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 120
      ttlSecondsAfterFinished: 3600
      template:
        metadata:
          labels: {app.kubernetes.io/name: job-cleaner}
        spec:
          restartPolicy: Never
          serviceAccountName: job-cleaner
          automountServiceAccountToken: true
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            seccompProfile: {type: RuntimeDefault}
          containers:
            - name: cleaner
              image: $IMG
              args: ["--older-than=60s", "--dry-run"]
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: {drop: ["ALL"]}
              resources:
                requests: {cpu: 20m, memory: 48Mi}
                limits: {memory: 96Mi}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes: [{name: tmp, emptyDir: {}}]
YAML
run <<'CMD'
kubectl apply -f cronjob.yaml && kubectl get cronjob job-cleaner -n p08-08-ops -o jsonpath='concurrencyPolicy={.spec.concurrencyPolicy} schedule={.spec.schedule} args={.spec.jobTemplate.spec.template.spec.containers[0].args}{"\n"}'
CMD

# The cleaner treats a Job as old after 60 seconds. Wait until the five that
# finished in step 16 are older than that, then add one that is not.
run <<'CMD'
while [ $(( $(date +%s) - OLD_DONE )) -lt 75 ]; do sleep 3; done
job_yaml fresh-1 p08-08-a 'echo done' | kubectl apply -f - && kubectl wait --for=condition=complete job/fresh-1 -n p08-08-a --timeout=120s
CMD
kubectl wait --for=condition=complete job/fresh-1 -n p08-08-a --timeout=5s >/dev/null 2>&1 || fail "fresh-1 did not complete"

echo '## step 21: the dry run, started by hand from the CronJob'
run <<'CMD'
kubectl create job dry-run-1 --from=cronjob/job-cleaner -n p08-08-ops && kubectl wait --for=condition=complete job/dry-run-1 -n p08-08-ops --timeout=120s && kubectl logs job/dry-run-1 -n p08-08-ops
CMD
run <<'CMD'
kubectl get jobs -A -l ops.bookstore.example/keep --no-headers -o custom-columns=NAMESPACE:.metadata.namespace,JOB:.metadata.name; kubectl get pods -A -l 'job-name in (old-1,old-2,old-3)' --no-headers | wc -l | tr -d ' '
CMD
expect 'the dry run deleted nothing' "[ \"\$(kubectl get jobs -A -l ops.bookstore.example/keep --no-headers | wc -l | tr -d ' ')\" = 7 ]"

echo '## step 22: the dry run read right, so take --dry-run out and run again'
run <<'CMD'
kubectl patch cronjob job-cleaner -n p08-08-ops --type=json -p '[{"op":"replace","path":"/spec/jobTemplate/spec/template/spec/containers/0/args","value":["--older-than=60s"]}]' && kubectl create job real-1 --from=cronjob/job-cleaner -n p08-08-ops && kubectl wait --for=condition=complete job/real-1 -n p08-08-ops --timeout=120s && kubectl logs job/real-1 -n p08-08-ops
CMD
echo '## step 23: what is left, and the Pods of the deleted Jobs'
for _ in $(seq 1 30); do
  [ "$(kubectl get pods -A -l 'job-name in (old-1,old-2,old-3)' --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && break
  sleep 2
done
run <<'CMD'
kubectl get jobs -A -l ops.bookstore.example/keep --no-headers -o custom-columns=NAMESPACE:.metadata.namespace,JOB:.metadata.name; kubectl get pods -A -l 'job-name in (old-1,old-2,old-3)' --no-headers | wc -l | tr -d ' '
CMD
expect 'three old Jobs are gone with their Pods' "[ \"\$(kubectl get jobs -A -l ops.bookstore.example/keep --no-headers | wc -l | tr -d ' ')\" = 4 ] && [ \"\$(kubectl get pods -A -l 'job-name in (old-1,old-2,old-3)' --no-headers | wc -l | tr -d ' ')\" = 0 ]"
expect 'keep-1, fresh-1, running-1 and old-4 survived' "kubectl get job keep-1 fresh-1 running-1 -n p08-08-a && kubectl get job old-4 -n p08-08-other"

echo '## step 24 (deliberate): someone labels a namespace the Role does not cover, and the cleaner is refused there'
run <<'CMD'
kubectl label ns p08-08-other ops.bookstore.example/job-cleaner=enabled && kubectl create job refused-1 --from=cronjob/job-cleaner -n p08-08-ops && kubectl wait --for=condition=failed job/refused-1 -n p08-08-ops --timeout=120s && kubectl logs job/refused-1 -n p08-08-ops; kubectl get job old-4 -n p08-08-other --no-headers -o custom-columns=JOB:.metadata.name
CMD
kubectl label ns p08-08-other ops.bookstore.example/job-cleaner- >/dev/null 2>&1
expect 'the refused run failed its Job and old-4 survived' "kubectl get job refused-1 -n p08-08-ops -o jsonpath='{.status.conditions[?(@.type==\"Failed\")].status}' | grep -q True && kubectl get job old-4 -n p08-08-other"

echo '## step 25 (deliberate): a dry run that deletes, because the server ignores the query parameter when a body is sent'
run <<'CMD'
for n in trap-1 trap-2; do job_yaml $n p08-08-a 'echo done' | kubectl apply -f -; done; kubectl wait --for=condition=complete job/trap-1 job/trap-2 -n p08-08-a --timeout=120s
CMD
kubectl wait --for=condition=complete job/trap-1 job/trap-2 -n p08-08-a --timeout=5s >/dev/null 2>&1 || fail "trap-1 and trap-2 did not complete"
run <<'CMD'
python -c "
from kubernetes import client, config
config.load_kube_config(); batch = client.BatchV1Api()
batch.delete_namespaced_job('trap-1', 'p08-08-a', dry_run='All', body=client.V1DeleteOptions(propagation_policy='Background'))
batch.delete_namespaced_job('trap-2', 'p08-08-a', body=client.V1DeleteOptions(propagation_policy='Background', dry_run=['All']))
"; kubectl get jobs trap-1 trap-2 -n p08-08-a --ignore-not-found -o name
CMD
expect 'the dry run in the body kept its Job, the one in the query did not' "[ \"\$(kubectl get jobs trap-1 trap-2 -n p08-08-a --ignore-not-found -o name)\" = job.batch/trap-2 ]"

echo '## step 26 (deliberate): a delete through the API with no propagation policy orphans the Pods'
run <<'CMD'
job_yaml orphan-demo p08-08-a 'echo done' | kubectl apply -f - && kubectl wait --for=condition=complete job/orphan-demo -n p08-08-a --timeout=120s
CMD
kubectl wait --for=condition=complete job/orphan-demo -n p08-08-a --timeout=5s >/dev/null 2>&1 || fail "orphan-demo did not complete"
run <<'CMD'
python -c "from kubernetes import client, config; config.load_kube_config(); client.BatchV1Api().delete_namespaced_job('orphan-demo', 'p08-08-a')" && sleep 5 && kubectl get job orphan-demo -n p08-08-a --ignore-not-found --no-headers | wc -l | tr -d ' ' && kubectl get pods -n p08-08-a -l job-name=orphan-demo --no-headers -o custom-columns=POD:.metadata.generateName,OWNER:.metadata.ownerReferences
CMD
expect 'the Pod outlived its deleted Job' "[ \"\$(kubectl get pods -n p08-08-a -l job-name=orphan-demo --no-headers | wc -l | tr -d ' ')\" = 1 ]"

echo '## part B, server-side apply from Python'
echo '## step 27: apply a ConfigMap key as the field manager ops-script, twice'
run <<'CMD'
python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info; python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info; kubectl get cm settings -n p08-08-a --show-managed-fields -o json | jq -c '.metadata.managedFields[] | {manager, operation}'
CMD
echo '## step 28: another manager takes the field with kubectl'
run <<'CMD'
kubectl apply --server-side --field-manager=hand-edit --force-conflicts -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: settings, namespace: p08-08-a}
data: {log_level: debug}
YAML
kubectl get cm settings -n p08-08-a -o jsonpath='{.data}{"\n"}'
CMD
echo '## step 29 (deliberate): the script applies its own value without force, and the server refuses'
run <<'CMD'
python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info; echo "exit=$?"
CMD
echo '## step 30: with --force it takes the field back, on purpose'
run <<'CMD'
python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info --force; kubectl get cm settings -n p08-08-a --show-managed-fields -o json | jq -c '.metadata.managedFields[] | {manager, operation}'
CMD
expect 'ops-script owns log_level again' "[ \"\$(kubectl get cm settings -n p08-08-a -o jsonpath='{.data.log_level}')\" = info ]"

echo '## step 31: footprint'
run <<'CMD'
docker stats --no-stream --format 'node container now: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/, "", v); v *= 1024} else {sub(/MiB/, "", v)} if (v > m) m = v} END {printf "node container peak: %d MiB in %d samples\n", m, NR}' samples.txt
cat /proc/pressure/memory 2>/dev/null || true  # the host's memory pressure; Linux only
CMD
echo "runtime: $(( $(date +%s) - START )) seconds"

echo '## done'
echo "failed checks: $FAILS"
[ -n "${LAB_SUMMARY:-}" ] && echo "08-08: $FAILS failed check(s)" >> "$LAB_SUMMARY"
[ "$FAILS" -eq 0 ]
