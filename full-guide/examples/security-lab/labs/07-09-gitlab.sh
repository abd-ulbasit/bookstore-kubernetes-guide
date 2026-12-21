#!/usr/bin/env bash
# Chapter 07.09, part C: GitLab CE and a GitLab Runner with the Kubernetes executor,
# one pipeline run. Tier A (kind), RUNNER ONLY: it needs about 6 GiB for GitLab CE
# and its image, so it is not reproducible on a small host and the script stops
# when MemAvailable is below 7000 MiB or cannot be read (no /proc/meminfo).
#
# What it shows. GitLab CE 19.7.0 starts as a container on the kind Docker network
# with the memory-constrained settings of GitLab's own documentation. A runner
# registers through the user-runner API (an authentication token, not a
# registration token). The runner manager runs in a restricted namespace; each job
# gets a Pod in a second restricted namespace (a build container, a helper
# container and a service container), with the security context set in the
# runner's config.toml and a Role cut down to the verbs GitLab documents. The same
# .gitlab-ci.yml that part B ran with gitlab-ci-local runs once, and the Pods the
# runner created are read while it runs.
#
# What it creates. In the kind cluster the context points at (it must start with
# kind-): namespaces p07-09-gl-runner and p07-09-gl-jobs (restricted), a runner
# release named r, a ServiceAccount for job Pods, and a Secret holding the runner
# token. On the Docker engine: one container, p07-09-gitlab, on the kind network at
# a fixed address. All of it is deleted at the end. Nothing here reaches a cloud:
# the downloads are the chart (charts.gitlab.io), images (Docker Hub,
# registry.gitlab.com) and the Go modules and tools the pipeline's jobs fetch.
# The GitLab instance is a throwaway with a random root password and plain HTTP on
# a private Docker address; never expose one like it.
#
# The cluster. The harness builds it from kind/cluster-restricted-default.yaml with
# etcd running unsafe-no-fsync: a lab cluster is disposable. Never set that on a
# cluster whose data you need.
#
# Tools. helm 3.22.1 and kubectl come from the machine. The runner chart is checked
# against the digest in the repository index and a pin; the runner and helper
# images and GitLab CE are pinned by digest. Steps that induce a failure are
# labelled "deliberate".
set +e

run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
STEP=0
step() { STEP=$((STEP+1)); echo "## step $STEP: $1"; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; echo; }
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 3; done; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
CI="$REPO/full-guide/examples/bookstore/ci"
CATALOG="$REPO/full-guide/examples/bookstore/app/catalog"
[ -f "$CI/gitlab/gitlab-ci.yml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kubectl helm jq curl base64; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
helm version --template '{{.Version}}' 2>/dev/null | grep -q '^v3\.22\.1' || { echo "helm v3.22.1 is required" >&2; exit 2; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
NODE="${ctx#kind-}-control-plane"
docker inspect "$NODE" >/dev/null 2>&1 || { echo "no kind node container $NODE" >&2; exit 2; }
# The memory guard fails closed: a host without /proc/meminfo (macOS, for one) cannot
# prove it has the memory, so the script stops there too.
[ -r /proc/meminfo ] || { echo "cannot read MemAvailable from /proc/meminfo; this part is runner evidence only" >&2; exit 2; }
avail=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
[ -n "$avail" ] && [ "$avail" -ge 7000 ] || { echo "MemAvailable is ${avail:-unknown} MiB; this part needs 7000 MiB or more and is runner evidence only" >&2; exit 2; }
for ns in p07-09-gl-runner p07-09-gl-jobs; do
  kubectl get ns "$ns" >/dev/null 2>&1 && { echo "namespace $ns exists; delete it first" >&2; exit 2; }
done
docker inspect p07-09-gitlab >/dev/null 2>&1 && { echo "container p07-09-gitlab exists; remove it first" >&2; exit 2; }

NSR=p07-09-gl-runner NSJ=p07-09-gl-jobs GL=p07-09-gitlab
GL_IMG=gitlab/gitlab-ce:19.7.0-ce.0@sha256:ee679d1bf127f7494bf39b8028193b4fab2dc71705856c19fc6f78ef94fc3716
RUNNER_IMG_TAG=alpine-v19.7.0@sha256:d98406bb9822398c685e22861fb70a0305f9bb6cd6c36138f862de91a4d7ead3
HELPER_IMG=registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v19.7.0@sha256:2a69e6be0adcf91963fe976c50afea278316ab4d6c22a2f99759c74c1c68b5db
RUNNER_CHART=0.96.0 RUNNER_CHART_SHA=e5f3aab398fcc1d8bd4b76b289e18c428b6a7f6a9fbe2d5bfa1c138b02633d0e
ALPINE=alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2

work=$(mktemp -d) && cd "$work" || exit 1
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
cleanup() {
  helm uninstall r -n $NSR >/dev/null 2>&1
  kubectl delete ns $NSR $NSJ --ignore-not-found --wait=false >/dev/null 2>&1
  docker rm -fv $GL >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
chart_fetch() {
  local f="$2-$3.tgz" pub
  rm -f "$f"
  if helm pull "$2" --repo "$1" --version "$3" >/dev/null 2>&1 &&
    curl -fsSL -o "$2-index.yaml" "${1%/}/index.yaml" &&
    pub=$(awk -v n="$2" -v v="$3" '/^    digest:/{d=$2} /^    name:/{nm=$2} /^    version:/ && $2==v && nm==n {print d}' "$2-index.yaml") &&
    [ "$(sha256_of "$f")" = "$pub" ] && [ "$pub" = "$4" ]; then
    echo "chart $2 $3: sha256 ${4:0:16}... matches the index and the pin"
    return 0
  fi
  rm -f "$f"
  echo "chart_fetch: $2 $3 did not pass its digest checks; removed, not installing" >&2
  return 1
}
rand() { head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
# glapi METHOD PATH [curl args]: an API call made from inside the GitLab container, so it
# works wherever the Docker engine runs. The Authorization header is read from GLAUTH.
glapi() {
  local m=$1 p=$2; shift 2
  docker exec -i -e AUTH="$GLAUTH" $GL sh -c 'curl -sS -X "$0" -H "$AUTH" "$@"' "$m" "http://localhost/api/v4$p" "$@"
}
mem_mib() { awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo 2>/dev/null; }

step "the host: memory before GitLab, and the kind network"
SUBNET=$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/' | head -1)
[ -n "$SUBNET" ] || { echo "no IPv4 subnet on the kind network"; exit 1; }
GLIP="$(echo "${SUBNET%/*}" | cut -d. -f1-3).200"
echo "kind network subnet: $SUBNET; GitLab will take $GLIP"
echo "MemAvailable before: $(mem_mib) MiB"
run <<'CMD'
kubectl get nodes
CMD

step "GitLab CE 19.7.0 with the memory-constrained settings, as a container on the kind network"
ROOTPW=$(rand)
OMNIBUS="external_url 'http://$GLIP'; puma['worker_processes'] = 0; sidekiq['concurrency'] = 10; prometheus_monitoring['enable'] = false; gitlab_kas['enable'] = false; gitlab_rails['env'] = {'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000'}; gitaly['env'] = {'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000', 'GITALY_COMMAND_SPAWN_MAX_PARALLEL' => '2'}; gitlab_rails['initial_root_password'] = '$ROOTPW'"
printf '%s' "$OMNIBUS" >omnibus.txt
echo "# the settings (the root password is generated for this run and not shown):"
echo "${OMNIBUS//$ROOTPW/<random>}" | sed 's/; /\n/g' 
echo
T0=$SECONDS
docker pull -q "$GL_IMG" >/dev/null 2>&1 || { echo "could not pull the GitLab image"; exit 1; }
echo "image pulled after $((SECONDS-T0)) seconds"
run <<CMD
docker run -d --name $GL --hostname gitlab.lab.test --network kind --ip $GLIP --shm-size 256m --memory 6g --memory-swap 6g --env GITLAB_OMNIBUS_CONFIG="\$(cat omnibus.txt)" $GL_IMG | cut -c1-12
CMD
ready() { docker exec $GL curl -sf -o /dev/null http://localhost/-/readiness; }
T1=$SECONDS
wait_until 1500 ready || { echo "GitLab did not become ready in 25 minutes"; docker logs --tail 30 $GL 2>&1 | cut -c1-200; exit 1; }
echo "GitLab answered /-/readiness after $((SECONDS-T1)) seconds"
sleep 20
each <<CMD
docker stats --no-stream --format 'gitlab container: {{.MemUsage}} ({{.MemPerc}} of its 6 GiB limit), {{.CPUPerc}} CPU' $GL
docker exec $GL gitlab-rake gitlab:env:info 2>/dev/null | grep -E '^(GitLab information|Version|Revision|Database adapter)' | head -4
CMD

step "an API token for root, then a project and a runner created through the API"
pat="glpat-$(rand)"
echo "creating a personal access token for root with gitlab-rails runner, GitLab's documented way (the token is not shown)"
docker exec $GL gitlab-rails runner "t = User.find_by_username('root').personal_access_tokens.create(scopes: ['api','create_runner'], name: 'lab', expires_at: 2.days.from_now); t.set_token('$pat'); t.save!" >/dev/null 2>&1
GLAUTH="PRIVATE-TOKEN: $pat"
echo
each <<'CMD'
glapi GET /user | jq -c '{username, is_admin}'
glapi POST /projects -H 'Content-Type: application/json' --data @- <<<'{"name":"catalog","visibility":"private","initialize_with_readme":false,"default_branch":"main"}' | jq -c '{id, path_with_namespace, default_branch}'
CMD
PID=$(glapi GET "/projects?search=catalog" | jq -r '.[0].id')
echo "project id: $PID"
RTOK=$(glapi POST /user/runners -H 'Content-Type: application/json' --data @- <<<"{\"runner_type\":\"project_type\",\"project_id\":$PID,\"description\":\"p07-09 kubernetes executor\",\"run_untagged\":true}" | jq -r '.token // empty')
[ -n "$RTOK" ] || { echo "no runner token; stopping"; exit 1; }
echo "runner created through POST /user/runners; its glrt- token is held in a variable and a Secret, never printed"
echo

step "the runner: a restricted namespace for the manager, a second for the job Pods, a Role cut to GitLab's documented verbs"
cat >runner-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-gl-runner
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-gl-jobs
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: p07-09-job, namespace: p07-09-gl-jobs}
automountServiceAccountToken: false
YAML
cat >values.yaml <<YAML
gitlabUrl: http://$GLIP
image:
  tag: $RUNNER_IMG_TAG
concurrent: 2
runners:
  secret: runner-token
  jobNamespace: p07-09-gl-jobs
  config: |
    [[runners]]
      [runners.kubernetes]
        namespace = "{{ default .Release.Namespace .Values.runners.jobNamespace }}"
        image = "$ALPINE"
        helper_image = "$HELPER_IMG"
        service_account = "p07-09-job"
        automount_service_account_token = false
        privileged = false
        allow_privilege_escalation = false
        poll_timeout = 600
        cpu_request = "250m"
        memory_request = "512Mi"
        memory_limit = "1Gi"
        helper_memory_request = "64Mi"
        helper_memory_limit = "256Mi"
        service_memory_request = "16Mi"
        service_memory_limit = "64Mi"
        [runners.kubernetes.pod_security_context]
          run_as_non_root = true
          run_as_user = 65532
          run_as_group = 65532
          fs_group = 65532
          [runners.kubernetes.pod_security_context.seccomp_profile]
            type = "RuntimeDefault"
        [runners.kubernetes.build_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.build_container_security_context.capabilities]
            drop = ["ALL"]
        [runners.kubernetes.helper_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.helper_container_security_context.capabilities]
            drop = ["ALL"]
        [runners.kubernetes.service_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.service_container_security_context.capabilities]
            drop = ["ALL"]
        [runners.kubernetes.init_permissions_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.init_permissions_container_security_context.capabilities]
            drop = ["ALL"]
        [[runners.kubernetes.volumes.empty_dir]]
          name = "tmp"
          mount_path = "/tmp"
rbac:
  create: true
  rules:
    - {apiGroups: [""], resources: ["pods"], verbs: ["create", "delete", "get", "list", "watch"]}
    - {apiGroups: [""], resources: ["pods/attach", "pods/exec"], verbs: ["create", "delete", "get", "patch"]}
    - {apiGroups: [""], resources: ["pods/log"], verbs: ["get", "list"]}
    - {apiGroups: [""], resources: ["secrets"], verbs: ["create", "delete", "get", "update"]}
    - {apiGroups: [""], resources: ["configmaps"], verbs: ["create", "delete", "get", "list", "update"]}
    - {apiGroups: [""], resources: ["services"], verbs: ["create", "get"]}
    - {apiGroups: [""], resources: ["serviceaccounts"], verbs: ["get"]}
    - {apiGroups: [""], resources: ["events"], verbs: ["list", "watch"]}
serviceAccount:
  create: true
podSecurityContext:
  runAsUser: 100
  fsGroup: 65533
  seccompProfile:
    type: RuntimeDefault
resources:
  requests: {cpu: 100m, memory: 128Mi}
  limits: {memory: 256Mi}
YAML
kubectl apply -f runner-ns.yaml >/dev/null 2>&1
kubectl -n $NSR create secret generic runner-token --from-literal=runner-registration-token= --from-literal=runner-token="$RTOK" >/dev/null 2>&1
chart_fetch https://charts.gitlab.io/ gitlab-runner $RUNNER_CHART $RUNNER_CHART_SHA || { echo "cannot continue"; exit 1; }
echo
each <<'CMD'
helm upgrade --install r ./gitlab-runner-0.96.0.tgz -n p07-09-gl-runner -f values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION|Release|Error)'
kubectl -n p07-09-gl-runner get pods
kubectl -n p07-09-gl-jobs get role -o json | jq -r '.items[] | .metadata.name as $n | .rules[] | "\(.resources|join(",")): \(.verbs|join(","))"'
CMD
run <<'CMD'
glapi GET "/runners/all" | jq -c '.[] | {description, runner_type, status, online}'
CMD

step "the same .gitlab-ci.yml, committed through the API; the runner picks the pipeline up"
mkdir -p src/ci
cp -R "$CATALOG"/. src/
cp "$CI/gitlab/gitlab-ci.yml" src/.gitlab-ci.yml
cp "$CI/gitlab/templates.yml" src/ci/templates.yml
( cd src && find . -type f | sed 's|^\./||' | while read -r f; do jq -n --arg p "$f" --arg c "$(base64 <"$f" | tr -d '\n')" '{action:"create",file_path:$p,encoding:"base64",content:$c}'; done ) | jq -s '{branch:"main",commit_message:"catalog and its pipeline",actions:.}' >commit.json
TP=$SECONDS
glapi POST "/projects/$PID/repository/commits" -H 'Content-Type: application/json' --data @- <commit.json | jq -c '{short_id, title, lines_added: .stats.additions}'
echo
: >pods-seen.txt
status=pending
while [ $((SECONDS-TP)) -lt 1500 ]; do
  kubectl -n $NSJ get pods -o json 2>/dev/null | jq -r '.items[] | "\(.metadata.name | sub("^runner-[a-z0-9]+-project-[0-9]+-concurrent-[0-9]+-[a-z0-9]+"; "runner-...")): containers \([.spec.containers[].name] | join(","))"' >>pods-seen.txt
  kubectl -n $NSJ get pods -o json 2>/dev/null | jq -c '.items[] | select(.spec.containers[]?.name=="build") | {pod: (.metadata.name|.[0:24]), podSecurity: .spec.securityContext, build: (.spec.containers[]|select(.name=="build")|.securityContext), memory_limits: ([.spec.containers[]|{(.name): .resources.limits.memory}]|add), automount: .spec.automountServiceAccountToken}' >>pod-sample.txt
  status=$(glapi GET "/projects/$PID/pipelines" | jq -r '.[0].status // "none"')
  case "$status" in success|failed|canceled|skipped) break ;; esac
  sleep 3
done
echo "pipeline status: $status after $((SECONDS-TP)) seconds"; echo
check "the pipeline succeeded on the Kubernetes executor" [ "$status" = success ]
PL=$(glapi GET "/projects/$PID/pipelines" | jq -r '.[0].id')
run <<'CMD'
glapi GET "/projects/$PID/pipelines/$PL/jobs?per_page=20" | jq -r 'sort_by(.id) | .[] | "\(.stage)\t\(.name)\t\(.status)\t\(.duration // 0 | floor)s\t\(.runner.description // "-")"'
CMD
echo "# the Pods the runner created for the jobs, as seen while they ran"
run <<'CMD'
sort -u pods-seen.txt | sed 's/-[a-z0-9]*$//' | sort -u | head -12
CMD
echo "# one build Pod's security context, as the runner wrote it from config.toml"
run <<'CMD'
tail -1 pod-sample.txt | jq .
CMD
check "a job Pod had a build, a helper and a service container" sh -c "grep -q 'build' pods-seen.txt && grep -q 'helper' pods-seen.txt && grep -q 'web' pods-seen.txt"
if [ "$status" != success ]; then
  echo "--- failed jobs' traces (tail)"
  for jid in $(glapi GET "/projects/$PID/pipelines/$PL/jobs" | jq -r '.[]|select(.status=="failed")|.id'); do
    echo "job $jid"; glapi GET "/projects/$PID/jobs/$jid/trace" | tail -14 | cut -c1-240
  done
  kubectl -n $NSR logs deploy/r-gitlab-runner --tail=25 2>&1 | cut -c1-200
fi

step "what the runner may do, from its ServiceAccount"
each <<'CMD'
kubectl auth can-i create pods -n p07-09-gl-jobs --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i create pods -n p07-09-gl-runner --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i create clusterrolebindings --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i get secrets -n p07-09-gl-jobs --as=system:serviceaccount:p07-09-gl-jobs:p07-09-job
CMD

step "the footprint: GitLab CE, the kind node, and the machine"
each <<CMD
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}} ({{.MemPerc}})' $GL $NODE
cat /proc/pressure/memory
CMD
echo "MemAvailable now: $(mem_mib) MiB"
KP=$(docker exec "$NODE" find /sys/fs/cgroup -maxdepth 3 -type d \( -name kubepods.slice -o -name kubelet-kubepods.slice \) 2>/dev/null | head -1)
[ -n "$KP" ] && echo "Pods on the node, peak (memory.peak, which counts page cache): $(docker exec "$NODE" cat "$KP/memory.peak" 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}')"
echo "GitLab container, anonymous memory now: $(docker exec $GL cat /sys/fs/cgroup/memory.stat 2>/dev/null | awk '/^anon /{printf "%.0f MiB\n", $2/1048576}')"
echo "GitLab container, memory.peak (counts page cache): $(docker exec $GL cat /sys/fs/cgroup/memory.peak 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}')"
echo "total script time: $SECONDS seconds"
echo

step "cleanup"
echo "checks failed: $FAILS"
exit $([ "$FAILS" = 0 ] && echo 0 || echo 1)
