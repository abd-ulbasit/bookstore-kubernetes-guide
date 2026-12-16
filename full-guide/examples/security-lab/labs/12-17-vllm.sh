#!/usr/bin/env bash
# Chapter 12.17, runner part: an engine that cannot allocate its KV cache at start.
# Tier A (kind), recorded on a GitHub Actions runner, not reproducible on a small
# host.
#
# What it shows. vLLM v0.35.0 (the CPU image 12.09 and 12.13 run) serving
# SmolLM2-135M, started three times against a KV cache of a fixed size, set with
# --kv-cache-memory-bytes (the CPU stand-in for the memory a GPU leaves for the
# cache). First with a 128 MiB cache and --max-model-len 8192, which needs more
# than the cache holds: the engine refuses to start and the Pod ends in Error,
# exit code 1, not OOMKilled. Then with --max-model-len lowered to the length the
# error message names, and then with the cache raised to 512 MiB. Both start and
# answer a request. The failing step is deliberate.
#
# Why a runner. The server requests 2 CPU and 3Gi with a 6Gi limit and the lab
# needs about 6 GiB of free disk for the image and the model volume (12.09 has the
# numbers), so it does not fit the 4-core, 7 GiB lab laptop. This is CPU memory,
# not a GPU: it shows the sizing check and its log line, not CUDA behaviour.
#
# What it creates. Nothing outside the cluster it is given. It refuses to run
# unless the kubectl context starts with kind-, and it creates one namespace,
# p12-17-vllm, labelled restricted for enforce, audit and warn. There is no
# exception. The namespace has a default-deny NetworkPolicy and no allow: the
# model is copied in with kubectl and the server is called from inside its own
# Pod. The model comes from the public hub at a pinned commit, over the runner's
# network, checked against the SHA-256 of every file. It deletes the namespace at
# the end.
#
# Tools. kind and kubectl come from the harness or the reader. vLLM and the
# loader image are pinned by digest. Needs curl, sha256sum, jq, awk and docker.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS=p12-17-vllm
REPO=HuggingFaceTB/SmolLM2-135M-Instruct
REV=12fd25f77366fa6b3b4b768ec3050bf629380bac
VLLM_IMAGE=vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
PY_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
export NS VLLM_IMAGE PY_IMAGE

docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kubectl jq awk curl sha256sum; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
have_ns=0
cleanup() {
  if [ "$have_ns" = 1 ]; then kubectl delete ns "$NS" --wait=false >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

echo '## part C, step 1: the cluster is a kind cluster, and one restricted namespace with default-deny'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx" ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if kubectl get ns "$NS" >/dev/null 2>&1; then echo "refusing to run: namespace $NS exists" >&2; exit 2; fi
echo
cat >namespace.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p12-17-vllm
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-17-vllm}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: loader, namespace: p12-17-vllm}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: vllm, namespace: p12-17-vllm}
automountServiceAccountToken: false
YAML
run <<'CMD'
kubectl apply -f namespace.yaml
kubectl get ns "$NS" -L pod-security.kubernetes.io/enforce
CMD
have_ns=1

echo "## part C, step 2: the model, at commit $REV, every file checked against its SHA-256"
mkdir model
cat >model.sha256 <<'SUMS'
8eb740e8bbe4cff95ea7b4588d17a2432deb16e8075bc5828ff7ba9be94d982a  config.json
87b916edaaab66b3899b9d0dd0752727dff6666686da0504d89ae0a6e055a013  generation_config.json
0b54e8aa4e53d5383e2e4bc635a56b43f9647f7b13832d5d9ecd8f82dac4f510  merges.txt
5af571cbf074e6d21a03528d2330792e532ca608f24ac70a143f6b369968ab8c  model.safetensors
2b7379f3ae813529281a5c602bc5a11c1d4e0a99107aaa597fe936c1e813ca52  special_tokens_map.json
9ca9acddb6525a194ec8ac7a87f24fbba7232a9a15ffa1af0c1224fcd888e47c  tokenizer.json
4ec77d44f62efeb38d7e044a1db318f6a939438425312dfa333b8382dbad98df  tokenizer_config.json
82b84012e3add4d01d12ba14442026e49b8cbbaead1f79ecf3d919784f82dc79  vocab.json
SUMS
run <<'CMD'
for f in $(awk '{print $2}' model.sha256); do curl -fsSL --retry 3 -o model/$f "https://huggingface.co/$REPO/resolve/$REV/$f" || echo "download failed: $f"; done; (cd model && sha256sum -c ../model.sha256)
du -sh model | cut -f1
CMD
check "every model file matches its pinned SHA-256" bash -c 'cd model && sha256sum -c ../model.sha256'
[ "$FAILS" -eq 0 ] || { echo 'model checksum mismatch, stopping' >&2; exit 2; }

echo '## part C, step 3: a volume for the model, a loader Pod, and the model copied in'
cat >loader.yaml <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: models, namespace: p12-17-vllm}
spec:
  accessModes: ["ReadWriteOnce"]
  resources: {requests: {storage: 2Gi}}
---
apiVersion: v1
kind: Pod
metadata: {name: loader, namespace: p12-17-vllm, labels: {app: loader}}
spec:
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: loader
      image: ${PY_IMAGE}
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 512Mi}
      volumeMounts:
        - {name: models, mountPath: /models}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: models, persistentVolumeClaim: {claimName: models}}
    - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
kubectl apply -f loader.yaml | grep -E 'pod|persistentvolumeclaim'
kubectl -n "$NS" wait --for=condition=Ready pod/loader --timeout=300s
kubectl -n "$NS" exec loader -- mkdir -p /models/smollm2 && tar -C model -cf - . | kubectl -n "$NS" exec -i loader -- tar -xf - -C /models/smollm2 --no-same-owner
kubectl -n "$NS" exec loader -- du -sh /models/smollm2
kubectl -n "$NS" delete pod loader --wait=true >/dev/null && echo "loader removed; the volume stays"
CMD

# A vLLM Pod that serves the model with a KV cache of KVBYTES bytes and a maximum
# context of MAXLEN tokens. NAME, MAXLEN, KVBYTES. restartPolicy Never, so a start
# that fails ends the Pod instead of restarting it, and the log stays readable.
mkvllm() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: p12-17-vllm, labels: {app: vllm}}
spec:
  restartPolicy: Never
  serviceAccountName: vllm
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: vllm
      image: ${VLLM_IMAGE}
      args: ["/models/smollm2", "--served-model-name", "smollm2", "--host", "0.0.0.0", "--port", "8000", "--dtype", "float32", "--max-model-len", "$2", "--max-num-seqs", "4", "--kv-cache-memory-bytes", "$3"]
      env:
        - {name: HF_HUB_OFFLINE, value: "1"}
        - {name: VLLM_NO_USAGE_STATS, value: "1"}
        - {name: DO_NOT_TRACK, value: "1"}
        - {name: HOME, value: /tmp}
        - {name: XDG_CACHE_HOME, value: /tmp/.cache}
        - {name: XDG_CONFIG_HOME, value: /tmp/.config}
      ports: [{containerPort: 8000}]
      startupProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 10, failureThreshold: 90}
      resources:
        requests: {cpu: "2", memory: 3Gi}
        limits: {memory: 6Gi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: tmp, mountPath: /tmp}
        - {name: shm, mountPath: /dev/shm}
  volumes:
    - {name: models, persistentVolumeClaim: {claimName: models, readOnly: true}}
    - {name: tmp, emptyDir: {sizeLimit: 2Gi}}
    - {name: shm, emptyDir: {medium: Memory, sizeLimit: 1Gi}}
YAML
}
await() { # POD PHASE SECONDS
  local i
  for i in $(seq 1 "$3"); do
    [ "$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "$2" ] && return 0
    sleep 1
  done
  return 1
}
# The lines of the engine's log that carry the verdict, without the process prefix.
verdict() { kubectl -n "$NS" logs "$1" 2>&1 | grep -E "$2" | fold -s -w 100 | sed 's/[[:space:]]*$//'; }

cat >ask.py <<'PY'
import json, urllib.request
req = urllib.request.Request("http://localhost:8000/v1/completions",
    data=json.dumps({"model": "smollm2", "prompt": "Kubernetes is", "max_tokens": 8, "temperature": 0}).encode(),
    headers={"Content-Type": "application/json"})
r = json.load(urllib.request.urlopen(req, timeout=120))
print(json.dumps({"model": r["model"], "completion_tokens": r["usage"]["completion_tokens"]}))
PY

echo '## part C, step 4: the arithmetic for this model: 46,080 bytes per token in float32, and what 8,192 tokens need'
run <<'CMD'
awk 'BEGIN{b=2*30*3*64*4; need=8192*b; have=134217728; printf "KV bytes per token = 2 x 30 x 3 x 64 x 4 = %d\n", b; printf "8192 tokens need %d bytes = %.3f GiB\n", need, need/1073741824; printf "a cache of %d bytes holds %d tokens = %.3f GiB\n", have, have/b, have/1073741824}'
CMD

echo '## part C, step 5: DELIBERATE FAILURE: --max-model-len 8192 with a 128 MiB KV cache (134217728 bytes)'
mkvllm vllm-refused 8192 134217728 >vllm-refused.yaml
run <<'CMD'
kubectl apply -f vllm-refused.yaml
CMD
await vllm-refused Failed 1200
run <<'CMD'
kubectl -n "$NS" get pod vllm-refused
kubectl -n "$NS" get pod vllm-refused -o json | jq -c '.status.containerStatuses[0].state.terminated | {reason, exitCode}'
verdict vllm-refused "^ValueError|^RuntimeError"
CMD
check "the engine refused to start and the Pod was not OOMKilled" bash -c "kubectl -n $NS get pod vllm-refused -o json | jq -e '.status.containerStatuses[0].state.terminated | .reason != \"OOMKilled\" and .exitCode != 0 and .exitCode != 137'"
check "the log names the KV cache as the cause" bash -c "kubectl -n $NS logs vllm-refused 2>&1 | grep -q 'KV cache is needed, which is larger than the available KV cache memory'"
kubectl -n "$NS" delete pod vllm-refused --wait=true >/dev/null 2>&1
echo

echo '## part C, step 6: fix 1, keep the cache and lower --max-model-len to what fits (2048)'
mkvllm vllm-short 2048 134217728 >vllm-short.yaml
run <<'CMD'
kubectl apply -f vllm-short.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/vllm-short --timeout=1200s
verdict vllm-short "KV cache size"
kubectl -n "$NS" exec -i vllm-short -- python3 - < ask.py
CMD
check "a 2048-token context starts in the 128 MiB cache" kubectl -n "$NS" wait --for=condition=Ready pod/vllm-short --timeout=5s
kubectl -n "$NS" delete pod vllm-short --wait=true >/dev/null 2>&1

echo '## part C, step 7: fix 2, keep --max-model-len 8192 and raise the cache to 512 MiB (536870912 bytes)'
mkvllm vllm-large 8192 536870912 >vllm-large.yaml
run <<'CMD'
kubectl apply -f vllm-large.yaml
kubectl -n "$NS" wait --for=condition=Ready pod/vllm-large --timeout=1200s
verdict vllm-large "KV cache size"
kubectl -n "$NS" exec -i vllm-large -- python3 - < ask.py
CMD
check "a 8192-token context starts in the 512 MiB cache" kubectl -n "$NS" wait --for=condition=Ready pod/vllm-large --timeout=5s

echo '## part C, step 8: the footprint, with the last server still running'
NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}" --format '{{.Names}}' | head -1)
run <<'CMD'
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,CPU_REQ:.spec.containers[0].resources.requests.cpu,MEM_REQ:.spec.containers[0].resources.requests.memory,MEM_LIMIT:.spec.containers[0].resources.limits.memory
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>&1
nproc
CMD

echo '## part C, step 9: tear down'
run <<'CMD'
kubectl delete ns "$NS" --wait=true --timeout=300s
kubectl get ns "$NS" 2>&1 | head -2
CMD
have_ns=0
echo "checks failed: $FAILS"
echo '## done'
exit $((FAILS > 0))
