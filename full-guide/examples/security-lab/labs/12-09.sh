#!/usr/bin/env bash
# Chapter 12.09: securing LLM serving and the model supply chain. Tier A (kind).
#
# Run this ONLY against a kind cluster you own. The kubectl context must start
# with kind-, and Docker must be the engine that runs that cluster, because the
# script builds one image and loads it into the cluster. It needs about 6 GiB
# of free disk for the vLLM CPU image and 4 vCPU and 16 GiB of memory.
#
# What it shows, in five parts:
#   1  one tools image, built from a digest-pinned base and a hash-locked
#      requirements file (12-09-requirements.txt): ModelScan 0.8.8,
#      picklescan 1.0.5, model-signing 1.1.1, safetensors 0.8.0 and a CycloneDX
#      library. No tool is downloaded unchecked.
#   2  a clean pickle checkpoint and two hostile ones, scanned with both
#      scanners inside a sandbox with no network; the file one scanner passes;
#      conversion of the clean checkpoint to safetensors.
#   3  a real model (SmolLM2-135M-Instruct) fetched at a pinned commit and
#      checked against the hash the hub publishes; an ML-BOM validated against
#      the CycloneDX 1.6 schema; the model signed with a key, then verified,
#      then verified again after a one-byte change.
#   4  vLLM 0.35.0 (CPU image, pinned by digest) in a restricted namespace: an
#      admission policy on model sources, a signature check in an init
#      container, a tampered copy refused at load, vLLM's own key and the
#      routes it does not cover, an authenticating gateway with a per-tenant
#      rate limit and a body cap, a token cap from the context length, and a
#      NetworkPolicy that leaves the model server no egress.
#   5  an egress gateway that allows one upstream hostname and refuses another,
#      with a request cap, behind a NetworkPolicy that gives the caller no other
#      way out.
#
# It creates three namespaces, p12-09-llm, p12-09-client and p12-09-egress, all
# labelled restricted, one cluster-scoped admission policy and its binding,
# both named p12-09-*, and the image p12-09-tools:lab. It deletes all of them.
# The model files are downloaded from the public hub; no account, token or
# cloud resource is used. The signing key is made in the work directory and is
# never printed. Generated API keys are never printed. A kind node is a
# container on the machine that runs kind, and nothing here reaches a cloud.
# The one hostile file that runs is a harmless print, loaded in a container
# with no network, a read-only root filesystem and no capabilities.
set +e

# Read a command from stdin, print it exactly as it runs, then run it. The
# output is also kept in $work/last.out for expect.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1 | tee "$work/last.out"; echo; }

fail=0
SUMMARY=${LAB_SUMMARY:-/dev/null}
# expect PATTERN LABEL: PATTERN must appear in the output of the last run.
# A miss is printed, so a transcript with one never becomes evidence.
expect() {
  if grep -qE -- "$1" "$work/last.out"; then
    echo "$2" >> "$SUMMARY"
  else
    echo "CHECK FAILED: $2 (wanted /$1/)"; fail=1
  fi
}

HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/12-09-requirements.txt" ] || { echo "12-09-requirements.txt is missing next to the script" >&2; exit 2; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
CLUSTER=${ctx#kind-}

# Pins. Each digest below was read from the registry on 2026-12-11.
REPO=HuggingFaceTB/SmolLM2-135M-Instruct
REV=12fd25f77366fa6b3b4b768ec3050bf629380bac
PYBASE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
VLLM=vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35
NGINX=nginx/nginx-unprivileged@sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55
TOOLS=p12-09-tools:lab
LLM=p12-09-llm
CLI=p12-09-client
EGR=p12-09-egress

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p art out keys model tools
chmod 777 art out
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    kubectl delete ns $LLM $CLI $EGR --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete validatingadmissionpolicybinding p12-09-model-serving --ignore-not-found >/dev/null 2>&1
    kubectl delete validatingadmissionpolicy p12-09-model-serving --ignore-not-found >/dev/null 2>&1
  fi
  docker rmi "$TOOLS" >/dev/null 2>&1
  rm -rf "$work" 2>/dev/null
}
trap cleanup EXIT

# Wait up to 300 seconds for p12-09 namespaces from an earlier run to go.
gone_wait() {
  local left i
  for i in $(seq 1 60); do
    left=$(kubectl get ns $LLM $CLI $EGR --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')
    [ "$left" = 0 ] && return 0
    sleep 5
  done
  return 1
}

echo '## part 1: the tools, pinned and hash-checked'

echo '## step 1: what this host runs'
run <<'CMD'
kubectl version 2>&1 | grep -E 'Client Version|Server Version'; docker version --format 'docker server {{.Server.Version}}'; df -h / | tail -1 | awk '{print "disk free on /: " $4}'
CMD

echo '## step 2: build the tools image from a pinned base and a hash-locked requirements file'
cp "$HERE/12-09-requirements.txt" tools/requirements.txt
cat > tools/Dockerfile <<DOCKER
FROM $PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps -r /tmp/requirements.txt && rm /tmp/requirements.txt
ENV HOME=/tmp PYTHONDONTWRITEBYTECODE=1
USER 65532:65532
WORKDIR /tmp
DOCKER
run <<'CMD'
grep -c -- '--hash=sha256:' tools/requirements.txt; docker build -q -t p12-09-tools:lab tools >/dev/null && echo built p12-09-tools:lab
CMD
expect 'built p12-09-tools:lab' 'the tools image built from hash-locked requirements'
docker image inspect p12-09-tools:lab >/dev/null 2>&1 || { echo 'the tools image did not build; stopping' >&2; exit 2; }
run <<'CMD'
docker run --rm p12-09-tools:lab pip list --format=freeze | grep -iE '^(modelscan|picklescan|model-signing|safetensors|numpy|cyclonedx-python-lib)=='
CMD

echo '## part 2: a model file is code until it is shown otherwise'

echo '## step 3: make a clean checkpoint and two hostile ones, in a sandbox'
cat > art-make.py <<'PY'
import pickle, timeit
import numpy as np

weights = {"embed": np.arange(12, dtype=np.float32).reshape(3, 4), "bias": np.zeros(4, dtype=np.float32)}
pickle.dump(weights, open("/art/clean.pkl", "wb"))

class Exec:
    def __reduce__(self):
        return (exec, ("print('payload ran')",))
pickle.dump(Exec(), open("/art/hostile-exec.pkl", "wb"))

class Timeit:
    def __reduce__(self):
        return (timeit.timeit, ("print('payload ran')", "pass", timeit.default_timer, 1))
pickle.dump(Timeit(), open("/art/hostile-timeit.pkl", "wb"))
PY
cp art-make.py art/.make.py
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 -v "$work/art:/art" p12-09-tools:lab python -I /art/.make.py && wc -c art/*.pkl
CMD

echo '## step 4: ModelScan on the clean file, then (deliberate: a scan that fails) on a hostile one'
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/clean.pkl 2>&1 | tail -3; echo "exit=${PIPESTATUS[0]}"
CMD
expect 'No issues found' 'ModelScan passes the clean checkpoint'
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/hostile-exec.pkl 2>&1 | grep -E 'Total Issues:|CRITICAL: |Description'; echo "exit=${PIPESTATUS[0]}"
CMD
expect "unsafe operator 'exec' from module 'builtins'" 'ModelScan flags builtins exec'

echo '## step 5: picklescan on the same three files'
run <<'CMD'
for f in clean hostile-exec hostile-timeit; do docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab picklescan -p /art/$f.pkl 2>&1 | grep -E 'FOUND|Infected files'; echo "$f exit=${PIPESTATUS[0]}"; done
CMD
expect "dangerous import 'timeit timeit' FOUND" 'picklescan flags timeit.timeit'

echo '## step 6 (deliberate: a scan that passes a hostile file): ModelScan on hostile-timeit.pkl'
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/hostile-timeit.pkl 2>&1 | tail -2; echo "exit=${PIPESTATUS[0]}"
CMD
expect 'No issues found' 'ModelScan 0.8.8 passes the timeit file'
echo '## step 6, continued (deliberate): load that file, in a container with no network and a read-only root'
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab python -I -c "import pickle; pickle.load(open('/art/hostile-timeit.pkl', 'rb'))"
CMD
expect 'payload ran' 'the file ModelScan passed runs its payload when loaded'

echo '## step 7: convert the clean checkpoint to safetensors, then scan and read the result'
cat > art/.convert.py <<'PY'
import json, pickle, struct
from safetensors.numpy import load_file, save_file

weights = pickle.load(open("/art/clean.pkl", "rb"))
save_file(weights, "/out/clean.safetensors")
raw = open("/out/clean.safetensors", "rb").read()
n = struct.unpack("<Q", raw[:8])[0]
print("header bytes:", n)
print("header:", json.dumps(json.loads(raw[8:8 + n]), sort_keys=True))
print("tensors:", {k: (v.dtype.name, list(v.shape)) for k, v in sorted(load_file("/out/clean.safetensors").items())})
PY
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" -v "$work/out:/out" p12-09-tools:lab python -I /art/.convert.py
CMD
expect '"embed"' 'safetensors holds named tensors'
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/out:/out:ro" p12-09-tools:lab modelscan -p /out/clean.safetensors --show-skipped 2>&1 | grep -E 'No issues|skipped|did not scan'
CMD
expect 'did not scan' 'ModelScan skips a safetensors file'

echo '## part 3: a real model, pinned, listed and signed'

echo "## step 8: fetch $REPO at commit $REV and check every file"
cat > model.sha256 <<'SUMS'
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
CMD
expect 'model.safetensors: OK' 'every downloaded file matches the pinned SHA-256'
# Silent gate: nothing below reads or builds from a file that is not the pinned one.
(cd model && sha256sum -c ../model.sha256) >/dev/null 2>&1 \
  || { rm -rf model; echo 'model checksum mismatch, stopping' >&2; exit 2; }
run <<'CMD'
curl -fsSL "https://huggingface.co/$REPO/raw/$REV/model.safetensors" | grep -E '^(oid|size)'; echo "local: sha256:$(sha256sum model/model.safetensors | cut -d' ' -f1)"
CMD
expect 'local: sha256:5af571cb' 'the local weights hash equals the oid the hub publishes'
run <<'CMD'
echo "pickle-format files: $(ls model | grep -cE '\.(bin|pt|pth|pkl|ckpt)$')"; echo "auto_map entries (custom code) in config.json: $(grep -c '"auto_map"' model/config.json)"
CMD

echo '## step 9: an ML-BOM for the service, validated against the CycloneDX 1.6 schema'
cat > art/.bom.py <<'PY'
import hashlib, json, sys
from cyclonedx.schema import SchemaVersion
from cyclonedx.validation.json import JsonStrictValidator

rev, repo, vllm_digest, nginx_digest = sys.argv[1:5]
weights = open("/model/model.safetensors", "rb").read()
cfg = json.load(open("/model/config.json"))
bom = {
    "bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
    "metadata": {"component": {"type": "application", "bom-ref": "llm-serving", "name": "llm-serving"}},
    "components": [
        {"type": "machine-learning-model", "bom-ref": "model", "name": repo, "version": rev,
         "licenses": [{"license": {"id": "Apache-2.0"}}],
         "hashes": [{"alg": "SHA-256", "content": hashlib.sha256(weights).hexdigest()}],
         "externalReferences": [{"type": "distribution", "url": f"https://huggingface.co/{repo}/tree/{rev}"}],
         "modelCard": {"modelParameters": {"task": "text-generation",
                                           "architectureFamily": "llama",
                                           "modelArchitecture": cfg["architectures"][0]}}},
        {"type": "container", "bom-ref": "runtime", "name": "vllm/vllm-openai-cpu", "version": "v0.35.0-x86_64",
         "hashes": [{"alg": "SHA-256", "content": vllm_digest}]},
        {"type": "container", "bom-ref": "gateway", "name": "nginx/nginx-unprivileged", "version": "1.31.11-alpine",
         "hashes": [{"alg": "SHA-256", "content": nginx_digest}]},
    ],
    "dependencies": [{"ref": "llm-serving", "dependsOn": ["model", "runtime", "gateway"]}],
}
text = json.dumps(bom, indent=2)
err = JsonStrictValidator(SchemaVersion.V1_6).validate_str(text)
print("schema 1.6:", "valid" if err is None else err)
open("/out/ai-bom.cdx.json", "w").write(text)
bom["components"][0]["type"] = "machine-learning-modell"
err = JsonStrictValidator(SchemaVersion.V1_6).validate_str(json.dumps(bom))
print("with a misspelt component type:", "valid" if err is None else str(err)[:70])
PY
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" -v "$work/model:/model:ro" -v "$work/out:/out" p12-09-tools:lab python -I /art/.bom.py "$REV" "$REPO" "${VLLM#*@sha256:}" "${NGINX#*@sha256:}"
CMD
expect 'schema 1.6: valid' 'the ML-BOM validates against the CycloneDX 1.6 schema'
expect 'misspelt component type: .*not one of' 'the schema refuses a misspelt component type'
run <<'CMD'
jq -c '.components[] | {type, name, version: (.version | .[0:12]), sha256: (.hashes[0].content | .[0:12])}' out/ai-bom.cdx.json; jq -c '.components[0].modelCard' out/ai-bom.cdx.json
CMD

echo '## step 10: sign the model with a key, verify it, then change one byte'
openssl ecparam -name prime256v1 -genkey -noout -out keys/key.priv 2>/dev/null
openssl ec -in keys/key.priv -pubout -out keys/pub.pem 2>/dev/null
chmod 644 keys/key.priv keys/pub.pem
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/model:/model:ro" -v "$work/out:/out" p12-09-tools:lab model_signing sign key /model --private_key /keys/key.priv --signature /out/model.sig; echo "exit=$?"
CMD
expect 'Signing succeeded' 'model-signing signs the model directory with a key'
run <<'CMD'
jq -r .dsseEnvelope.payload out/model.sig | base64 -d | jq -c '{predicateType, files: [.predicate.resources[].name]}'
CMD
run <<'CMD'
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/model:/model:ro" -v "$work/out:/out:ro" p12-09-tools:lab model_signing verify key /model --signature /out/model.sig --public_key /keys/pub.pem; echo "exit=$?"
CMD
expect 'Verification succeeded' 'verification passes on the signed bytes'
cp -r model model-changed && printf ' ' >> model-changed/config.json
cp -r model model-extra && echo x > model-extra/extra.bin
echo '## step 10, continued (deliberate: two verifications that fail): a one-byte change, then an extra file'
run <<'CMD'
for d in model-changed model-extra; do docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/$d:/model:ro" -v "$work/out:/out:ro" p12-09-tools:lab model_signing verify key /model --signature /out/model.sig --public_key /keys/pub.pem 2>&1 | cut -c1-110; echo "$d exit=${PIPESTATUS[0]}"; done
CMD
expect "Hash mismatch for .+config.json" 'a one-byte change fails verification'
expect "Extra files found in model 'model': extra.bin" 'an unsigned extra file fails verification'
rm -rf model-changed model-extra

echo '## part 4: serving on a kind cluster you own'
have_cluster=1
echo '## step 11: three restricted namespaces, one ServiceAccount per workload, default-deny'
kubectl delete ns $LLM $CLI $EGR --ignore-not-found --wait=false >/dev/null 2>&1
if ! gone_wait; then echo 'a p12-09 namespace is still terminating after 300 seconds; rerun later' >&2; exit 2; fi
kind load docker-image p12-09-tools:lab --name "$CLUSTER" >/dev/null 2>&1
{
  for ns in $LLM $CLI $EGR; do
    cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $ns
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
YAML
  done
} > namespaces.yaml
# default-deny needs its namespace first; apply the namespaces, then the rest.
run <<'CMD'
kubectl apply -f namespaces.yaml 2>&1 | grep -E 'namespace/|networkpolicy'
CMD
for ns in $LLM; do for sa in llm gateway loader; do kubectl create sa $sa -n $ns >/dev/null 2>&1; done; done
for sa in client; do kubectl create sa $sa -n $CLI >/dev/null 2>&1; done
for sa in agent egress-gw stub; do kubectl create sa $sa -n $EGR >/dev/null 2>&1; done
run <<'CMD'
kubectl get sa -A --no-headers | grep p12-09 | awk '{print $1, $2}'; kubectl get ns $LLM $CLI $EGR -L pod-security.kubernetes.io/enforce
CMD
# Keys: one per tenant, one the gateway alone holds for vLLM. Never printed.
KEY_A="sk-lab-$(openssl rand -hex 12)"
KEY_B="sk-lab-$(openssl rand -hex 12)"
KEY_UP="sk-lab-$(openssl rand -hex 12)"
echo '$ kubectl create secret generic vllm-key ... (the key is generated and not printed)'
kubectl create secret generic vllm-key -n $LLM --from-literal=VLLM_API_KEY="$KEY_UP" >/dev/null
kubectl create configmap model-pubkey -n $LLM --from-file=pub.pem=keys/pub.pem >/dev/null
echo
cat > pvc.yaml <<'YAML'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: models
  namespace: p12-09-llm
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 2Gi
YAML
kubectl apply -f pvc.yaml >/dev/null

echo '## step 12: an admission rule on image digests, model sources and pinned revisions'
cat > policy.yaml <<'YAML'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: p12-09-model-serving
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  matchConditions:
    - name: lab-namespaces-only
      expression: "request.namespace.startsWith('p12-09-')"
  validations:
    - expression: >-
        object.spec.containers.all(c, c.image.contains('@sha256:') || c.image.startsWith('p12-09-tools:')) &&
        (!has(object.spec.initContainers) || object.spec.initContainers.all(c, c.image.contains('@sha256:') || c.image.startsWith('p12-09-tools:')))
      message: "every image must be pinned by digest (the locally built p12-09-tools image is the one exception)"
      reason: Invalid
    - expression: >-
        object.spec.containers.all(c, !(has(c.args) && c.args.exists(a, a == '--trust-remote-code'))) &&
        (!has(object.spec.initContainers) || object.spec.initContainers.all(c, !(has(c.args) && c.args.exists(a, a == '--trust-remote-code'))))
      message: "--trust-remote-code runs code from the model repository and is not allowed"
      reason: Invalid
    - expression: >-
        object.spec.containers.all(c, !c.image.startsWith('vllm/') || (has(c.args) && size(c.args) > 0 && c.args[0].startsWith('/models/')))
      message: "vLLM must serve a verified local path under /models/, not a hub name"
      reason: Invalid
    - expression: >-
        !object.spec.containers.exists(c, c.image.startsWith('vllm/')) ||
        (has(object.metadata.annotations) && 'models.example/source' in object.metadata.annotations &&
         object.metadata.annotations['models.example/source'].matches('^hf://HuggingFaceTB/[A-Za-z0-9._-]+@[0-9a-f]{40}$'))
      message: "a vLLM Pod must declare models.example/source as hf://HuggingFaceTB/<name>@<40-hex commit>"
      reason: Invalid
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: p12-09-model-serving
spec:
  policyName: p12-09-model-serving
  validationActions: ["Deny"]
YAML
run <<'CMD'
kubectl apply -f policy.yaml; kubectl get validatingadmissionpolicy p12-09-model-serving -o jsonpath='{.status.typeChecking}'; echo
CMD

# The serving Pod. LLM_DIR names the model directory under /models.
llm_pod() { # name dir cpu-request memory-request
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $LLM
  labels:
    app: $1
  annotations:
    models.example/source: "hf://$REPO@$REV"
spec:
  serviceAccountName: llm
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    - name: verify
      image: $TOOLS
      command: ["model_signing", "verify", "key", "/models/$2", "--signature", "/models/model.sig", "--public_key", "/keys/pub.pem"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 1Gi}
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: keys, mountPath: /keys, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  containers:
    - name: vllm
      image: $VLLM # v0.35.0-x86_64
      args: ["/models/$2", "--served-model-name", "smollm2", "--host", "0.0.0.0", "--port", "8000", "--dtype", "float32", "--max-model-len", "512", "--max-num-seqs", "4"]
      env:
        - {name: HF_HUB_OFFLINE, value: "1"}
        - {name: VLLM_NO_USAGE_STATS, value: "1"}
        - {name: DO_NOT_TRACK, value: "1"}
        - {name: HOME, value: /tmp}
        - {name: XDG_CACHE_HOME, value: /tmp/.cache}
        - {name: XDG_CONFIG_HOME, value: /tmp/.config}
        - {name: VLLM_CPU_KVCACHE_SPACE, value: "1"}
        - name: VLLM_API_KEY
          valueFrom:
            secretKeyRef: {name: vllm-key, key: VLLM_API_KEY}
      ports:
        - {containerPort: 8000}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: "$3", memory: $4}
        limits: {memory: 6Gi}
      startupProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 10
        failureThreshold: 90
      readinessProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 10
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: tmp, mountPath: /tmp}
        - {name: shm, mountPath: /dev/shm}
  volumes:
    - name: models
      persistentVolumeClaim: {claimName: models, readOnly: true}
    - name: keys
      configMap: {name: model-pubkey}
    - {name: tmp, emptyDir: {sizeLimit: 2Gi}}
    - {name: shm, emptyDir: {medium: Memory, sizeLimit: 1Gi}}
YAML
}
llm_pod llm smollm2 2 3Gi > llm.yaml
llm_pod llm-tampered tampered 100m 256Mi > llm-tampered.yaml
cat > llm-svc.yaml <<YAML
apiVersion: v1
kind: Service
metadata:
  name: llm
  namespace: $LLM
spec:
  selector:
    app: llm
  ports:
    - {port: 8000, targetPort: 8000}
YAML

# Wait until the binding enforces, using a server dry run of a Pod it refuses.
sed 's|image: vllm/vllm-openai-cpu@sha256:[0-9a-f]*.*|image: vllm/vllm-openai-cpu:v0.35.0-x86_64|' llm.yaml > probe.yaml
for i in $(seq 1 30); do
  kubectl apply --dry-run=server -f probe.yaml 2>&1 | grep -q 'denied request' && { echo "binding enforced after about $i second(s)"; break; }
  sleep 1
done
echo

echo '## step 12, continued (deliberate: five Pods the policy refuses, then the one it admits)'
run <<'CMD'
sed 's|image: vllm/vllm-openai-cpu@sha256:[0-9a-f]*.*|image: vllm/vllm-openai-cpu:v0.35.0-x86_64|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
CMD
expect 'every image must be pinned by digest' 'a tag-only image is refused'
run <<'CMD'
sed 's|"--max-num-seqs"|"--trust-remote-code", "--max-num-seqs"|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
CMD
expect '--trust-remote-code runs code' '--trust-remote-code is refused'
run <<'CMD'
sed 's|args: \["/models/smollm2"|args: ["HuggingFaceTB/SmolLM2-135M-Instruct"|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
CMD
expect 'not a hub name' 'a hub name instead of a local path is refused'
run <<'CMD'
sed -E 's|(models.example/source: .*)@[0-9a-f]{40}|\1@main|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
CMD
expect 'declare models.example/source' 'a moving revision is refused'
run <<'CMD'
sed 's|hf://HuggingFaceTB/|hf://attacker/|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
CMD
expect 'declare models.example/source' 'a source outside the allow-list is refused'
run <<'CMD'
kubectl apply --dry-run=server -f llm.yaml
CMD
expect 'created \(server dry run\)' 'the pinned, local, allow-listed Pod is admitted'

echo '## step 13: put the signed model on a volume, with a second copy that has one byte changed'
cat > loader.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: loader
  namespace: $LLM
  labels:
    app: loader
spec:
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: loader
      image: $TOOLS
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 512Mi}
      volumeMounts:
        - {name: models, mountPath: /models}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: models
      persistentVolumeClaim: {claimName: models}
    - {name: tmp, emptyDir: {}}
YAML
kubectl apply -f loader.yaml >/dev/null
run <<'CMD'
kubectl wait --for=condition=Ready pod/loader -n p12-09-llm --timeout=300s
CMD
run <<'CMD'
kubectl exec -n p12-09-llm loader -- mkdir -p /models/smollm2 && tar -C model -cf - . | kubectl exec -i -n p12-09-llm loader -- tar -xf - -C /models/smollm2 --no-same-owner && tar -C out -cf - model.sig | kubectl exec -i -n p12-09-llm loader -- tar -xf - -C /models --no-same-owner
CMD
run <<'CMD'
kubectl exec -n p12-09-llm loader -- sh -c 'cp -r /models/smollm2 /models/tampered && printf " " >> /models/tampered/config.json && ls /models && du -sh /models/smollm2 | cut -f1'
CMD
run <<'CMD'
kubectl delete pod loader -n p12-09-llm --wait=true >/dev/null && echo "loader removed; the volume stays"
CMD

echo '## step 14: start vLLM, with the signature check in an init container'
run <<'CMD'
kubectl apply -f llm.yaml -f llm-svc.yaml
CMD
for i in $(seq 1 90); do
  kubectl get pod llm -n $LLM -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null | grep -q true && break
  kubectl get pod llm -n $LLM -o json 2>/dev/null | grep -qE '"(ImagePullBackOff|ErrImagePull|CrashLoopBackOff|Error)"' && break
  sleep 10
done
run <<'CMD'
kubectl get pod llm -n p12-09-llm -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,READY:.status.containerStatuses[0].ready,INIT:.status.initContainerStatuses[0].state.terminated.reason
CMD
expect 'llm +Running +true +Completed' 'vLLM is ready after the init container verified the model'
if ! grep -qE 'llm +Running +true' "$work/last.out"; then
  echo '## diagnostics: the vLLM container did not become ready'
  kubectl describe pod llm -n $LLM 2>&1 | tail -25
  kubectl logs llm -n $LLM -c vllm --tail=40 2>&1
fi
run <<'CMD'
kubectl logs llm -n p12-09-llm -c verify
CMD
expect 'Verification succeeded' 'the init container verified the signature before vLLM started'
run <<'CMD'
kubectl exec -n p12-09-llm llm -c vllm -- sh -c 'id -u; touch /models/x 2>&1; touch /opt/x 2>&1; grep -E "^(Seccomp|CapEff|NoNewPrivs):" /proc/self/status'
CMD
expect 'Read-only file system' 'the model volume and the root filesystem are read-only'
cat > nonet.py <<'PY'
import socket
try:
    socket.create_connection(("huggingface.co", 443), timeout=8)
    print("connected")
except Exception as e:
    print("no connection:", type(e).__name__, e)
PY
run <<'CMD'
kubectl exec -i -n p12-09-llm llm -c vllm -- python -I - < nonet.py
CMD
expect 'no connection' 'the model server has no egress'
run <<'CMD'
kubectl exec -n p12-09-llm llm -c vllm -- python -c "import vllm; print('vllm', vllm.__version__)" 2>&1 | tail -1
CMD
expect 'vllm 0.35.0' 'the image runs vLLM 0.35.0'
echo '## step 14, continued: what the default seccomp profile costs vLLM on this CPU image'
run <<'CMD'
kubectl logs llm -n p12-09-llm -c vllm | grep -iE 'mempolicy|not permitted|numa' | cut -c1-170 | head -4; echo "matching log lines: $(kubectl logs llm -n p12-09-llm -c vllm | grep -ciE 'mempolicy|not permitted|numa')"
CMD

echo '## step 15 (deliberate: the model has changed): a Pod that mounts the tampered copy'
run <<'CMD'
kubectl apply -f llm-tampered.yaml
CMD
for i in $(seq 1 40); do
  kubectl get pod llm-tampered -n $LLM -o json 2>/dev/null | jq -e '.status.initContainerStatuses[0] | (.state.terminated // .lastState.terminated) != null' >/dev/null 2>&1 && break
  sleep 3
done
run <<'CMD'
kubectl get pod llm-tampered -n p12-09-llm -o json | jq -r '"init verify: exitCode=\((.status.initContainerStatuses[0] | (.state.terminated // .lastState.terminated)).exitCode)", "vllm container: \(.status.containerStatuses[0].state.waiting.reason)"'
CMD
expect 'exitCode=1' 'the tampered model fails the init container'
expect 'vllm container: PodInitializing' 'vLLM never started on the tampered model'
run <<'CMD'
kubectl logs llm-tampered -n p12-09-llm -c verify --tail=1 | cut -c1-120
CMD
expect "Hash mismatch for .+config.json" 'the verifier names the file that changed'
kubectl delete pod llm-tampered -n $LLM --wait=false >/dev/null 2>&1

echo '## step 16 (deliberate: the first version, a client that can reach vLLM): what its own key covers'
cat > direct.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-client-direct
  namespace: $LLM
spec:
  podSelector:
    matchLabels:
      app: llm
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: $CLI
      ports:
        - {protocol: TCP, port: 8000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-egress-direct
  namespace: $CLI
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: $LLM
          podSelector:
            matchLabels:
              app: llm
      ports:
        - {protocol: TCP, port: 8000}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
YAML
cat > client.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: $CLI
  labels:
    app: client
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: client
      image: $TOOLS
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {memory: 256Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
YAML
cat > probe.py <<'PY'
import collections, json, sys, urllib.error, urllib.request

url, opts = sys.argv[1], dict(zip(sys.argv[2::2], sys.argv[3::2]))
proxies = {"http": opts["--proxy"]} if "--proxy" in opts else {}
opener = urllib.request.build_opener(urllib.request.ProxyHandler(proxies))
body = None
if "--data" in opts:
    body = opts["--data"].encode()
elif "--bytes" in opts:
    body = json.dumps({"model": "smollm2", "prompt": "a" * int(opts["--bytes"]), "max_tokens": 1}).encode()
headers = {"Content-Type": "application/json"} if body else {}
if "--key" in opts:
    headers["Authorization"] = "Bearer " + opts["--key"]
show = int(opts.get("--show", "100"))
counts = collections.Counter()
last = ""
for _ in range(int(opts.get("--repeat", "1"))):
    req = urllib.request.Request(url, data=body, headers=headers)
    try:
        r = opener.open(req, timeout=float(opts.get("--timeout", "60")))
        code, text = r.status, r.read().decode(errors="replace")
    except urllib.error.HTTPError as e:
        code, text = e.code, e.read().decode(errors="replace")
    except Exception as e:
        code, text = "no answer", type(e).__name__ + ": " + str(getattr(e, "reason", e))
    counts[code] += 1
    last = text
if int(opts.get("--repeat", "1")) > 1:
    print("statuses:", dict(sorted(counts.items(), key=lambda kv: str(kv[0]))))
else:
    if "--pick" in opts:
        try:
            last = json.dumps(json.loads(last)[opts["--pick"]], sort_keys=True)
        except Exception:
            pass
    print(code, last.strip().replace("\n", " ")[:show])
PY
run <<'CMD'
kubectl apply -f direct.yaml -f client.yaml 2>&1 | grep -E 'created|configured'; kubectl wait --for=condition=Ready pod/client -n p12-09-client --timeout=300s
CMD
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/v1/models < probe.py
CMD
expect '^401' 'vLLM refuses /v1/models without its key'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/v1/models --key "$KEY_UP" --show 70 < probe.py
CMD
expect '^200' 'vLLM accepts its own key'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/metrics --show 40 < probe.py
CMD
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/tokenize --data '{"model":"smollm2","prompt":"hello"}' --show 60 < probe.py
CMD
expect '^200 .*count' 'with --api-key set, /tokenize still answers without a key'

echo '## step 17: an authenticating gateway in front, and NetworkPolicy that admits only the gateway'
cat > gateway.conf <<'NGINX'
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 256; }
http {
  client_body_temp_path /tmp/client_temp;
  proxy_temp_path /tmp/proxy_temp;
  fastcgi_temp_path /tmp/fastcgi_temp;
  uwsgi_temp_path /tmp/uwsgi_temp;
  scgi_temp_path /tmp/scgi_temp;
  log_format gw 'tenant=$tenant "$request_method $uri" $status';
  access_log /dev/stdout gw;
  map $http_authorization $tenant {
    default "";
    "Bearer @KEY_A@" tenant-a;
    "Bearer @KEY_B@" tenant-b;
  }
  limit_req_zone $tenant zone=per_tenant:1m rate=30r/m;
  limit_req_status 429;
  server {
    listen 8080;
    client_max_body_size 4k;
    location = /health { return 200 "ok\n"; }
    location ~ ^/v1/(completions|chat/completions|models)$ {
      if ($tenant = "") { return 401 "missing or unknown key\n"; }
      limit_req zone=per_tenant burst=5 nodelay;
      proxy_pass http://llm:8000;
      proxy_set_header Authorization "Bearer @KEY_UP@";
      proxy_read_timeout 120s;
    }
    location / { return 404; }
  }
}
NGINX
sed -e "s|@KEY_A@|$KEY_A|" -e "s|@KEY_B@|$KEY_B|" -e "s|@KEY_UP@|$KEY_UP|" gateway.conf > gateway.rendered
kubectl create secret generic gateway-conf -n $LLM --from-file=nginx.conf=gateway.rendered >/dev/null

# One nginx Deployment shape, used for the gateway, the egress gateway and the
# stub upstream. $1 name, $2 namespace, $3 ServiceAccount, $4 Secret with nginx.conf.
nginx_deploy() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
  namespace: $2
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $1
  template:
    metadata:
      labels:
        app: $1
    spec:
      serviceAccountName: $3
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        fsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nginx
          image: $NGINX # 1.31.11-alpine
          command: ["nginx", "-c", "/etc/nginx/nginx.conf", "-g", "daemon off;"]
          ports:
            - {containerPort: 8080}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 128Mi}
          readinessProbe:
            tcpSocket: {port: 8080}
            periodSeconds: 5
          volumeMounts:
            - {name: conf, mountPath: /etc/nginx/nginx.conf, subPath: nginx.conf, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: conf
          secret: {secretName: $4}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: $1
  namespace: $2
spec:
  selector:
    app: $1
  ports:
    - {port: 8080, targetPort: 8080}
YAML
}
nginx_deploy gateway $LLM gateway gateway-conf > gateway.yaml
cat > lockdown.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: llm-from-gateway
  namespace: $LLM
spec:
  podSelector:
    matchLabels:
      app: llm
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: gateway
      ports:
        - {protocol: TCP, port: 8000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gateway-in-and-out
  namespace: $LLM
spec:
  podSelector:
    matchLabels:
      app: gateway
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: $CLI
      ports:
        - {protocol: TCP, port: 8080}
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: llm
      ports:
        - {protocol: TCP, port: 8000}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-to-gateway
  namespace: $CLI
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: $LLM
          podSelector:
            matchLabels:
              app: gateway
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
YAML
run <<'CMD'
sed -E 's/Bearer sk-lab-[0-9a-f]+/Bearer <key>/' gateway.rendered
CMD
run <<'CMD'
kubectl apply -f lockdown.yaml -f gateway.yaml && kubectl wait --for=condition=Available deployment/gateway -n p12-09-llm --timeout=300s
CMD
run <<'CMD'
kubectl delete networkpolicy allow-client-direct -n p12-09-llm && kubectl delete networkpolicy client-egress-direct -n p12-09-client && kubectl get networkpolicy -A --no-headers | grep p12-09 | awk '{print $1, $2}'
CMD
sleep 5
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/metrics --timeout 6 < probe.py
CMD
expect '^no answer' 'after the lockdown the client cannot reach vLLM directly'

echo '## step 18: through the gateway: keys, routes, tokens, size and rate'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models < probe.py
CMD
expect '^401' 'the gateway refuses a request with no key'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models --key "$KEY_A" --show 70 < probe.py
CMD
expect '^200' 'tenant A reaches /v1/models through the gateway'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/metrics --key "$KEY_A" --show 28 < probe.py
CMD
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/tokenize --key "$KEY_A" --data '{"model":"smollm2","prompt":"hello"}' --show 28 < probe.py
CMD
expect '^404' 'routes outside the allow-list are not served'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --data '{"model":"smollm2","prompt":"The capital of France is","max_tokens":8,"temperature":0}' --pick usage < probe.py
CMD
expect '^200 \{"completion_tokens"' 'a completion answers through the gateway, with token counts'
echo '## step 18, continued (deliberate: four requests the limits refuse)'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --data '{"model":"smollm2","prompt":"The capital of France is","max_tokens":1000}' --show 150 < probe.py
CMD
expect '^400 .*max_model_len=512' 'a request past the context length is refused'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --bytes 5000 --show 0 < probe.py
CMD
expect '^413' 'a body over the cap is refused'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models --key "$KEY_B" --repeat 12 < probe.py
CMD
expect '429' 'tenant B is rate limited'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models --key "$KEY_A" --show 40 < probe.py
CMD
expect '^200' 'tenant A is not limited by tenant B'

echo '## step 19: the prompt does not reach the logs'
run <<'CMD'
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --data '{"model":"smollm2","prompt":"CANARY-7F3A is a made-up secret","max_tokens":2}' --pick usage < probe.py
CMD
run <<'CMD'
echo "vllm log lines with the canary: $(kubectl logs llm -n p12-09-llm -c vllm | grep -c CANARY-7F3A)"; echo "gateway log lines with the canary: $(kubectl logs deploy/gateway -n p12-09-llm | grep -c CANARY-7F3A)"; kubectl logs deploy/gateway -n p12-09-llm | grep '^tenant=' | sort | uniq -c
CMD
expect 'vllm log lines with the canary: 0' 'vLLM does not log the prompt by default'
expect 'gateway log lines with the canary: 0' 'the gateway log carries no prompt'

echo '## part 5: egress to an LLM API, by hostname'
echo '## step 20: an agent namespace, a stub upstream with two names, and an egress gateway'
cat > egress-gw.conf <<NGINX
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 256; }
http {
  client_body_temp_path /tmp/client_temp;
  proxy_temp_path /tmp/proxy_temp;
  fastcgi_temp_path /tmp/fastcgi_temp;
  uwsgi_temp_path /tmp/uwsgi_temp;
  scgi_temp_path /tmp/scgi_temp;
  log_format eg '"\$request_method \$scheme://\$host\$uri" \$status';
  access_log /dev/stdout eg;
  resolver $(kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}') valid=10s ipv6=off;
  map \$host \$allowed {
    default 0;
    llm-api.p12-09-egress.svc.cluster.local 1;
  }
  limit_req_zone \$binary_remote_addr zone=calls:1m rate=30r/m;
  limit_req_status 429;
  server {
    listen 8080;
    location / {
      if (\$allowed = 0) { return 403 "egress to this host is not on the allow-list\n"; }
      limit_req zone=calls burst=5 nodelay;
      proxy_pass http://\$host\$uri\$is_args\$args;
      proxy_set_header Host \$host;
    }
  }
}
NGINX
cat > stub.conf <<'NGINX'
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 64; }
http {
  client_body_temp_path /tmp/client_temp;
  proxy_temp_path /tmp/proxy_temp;
  fastcgi_temp_path /tmp/fastcgi_temp;
  uwsgi_temp_path /tmp/uwsgi_temp;
  scgi_temp_path /tmp/scgi_temp;
  access_log off;
  server {
    listen 8080;
    location / { default_type application/json; return 200 '{"served_by":"stub","host":"$host"}'; }
  }
}
NGINX
kubectl create secret generic egress-gw-conf -n $EGR --from-file=nginx.conf=egress-gw.conf >/dev/null
kubectl create secret generic stub-conf -n $EGR --from-file=nginx.conf=stub.conf >/dev/null
{
  nginx_deploy egress-gw $EGR egress-gw egress-gw-conf
  echo '---'
  nginx_deploy stub $EGR stub stub-conf
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: llm-api
  namespace: $EGR
spec:
  selector:
    app: stub
  ports:
    - {port: 80, targetPort: 8080}
---
apiVersion: v1
kind: Service
metadata:
  name: exfil
  namespace: $EGR
spec:
  selector:
    app: stub
  ports:
    - {port: 80, targetPort: 8080}
---
apiVersion: v1
kind: Pod
metadata:
  name: agent
  namespace: $EGR
  labels:
    app: agent
spec:
  serviceAccountName: agent
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: agent
      image: $TOOLS
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {memory: 256Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: agent-to-egress-gw
  namespace: $EGR
spec:
  podSelector:
    matchLabels:
      app: agent
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: egress-gw
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: egress-gw-in-and-out
  namespace: $EGR
spec:
  podSelector:
    matchLabels:
      app: egress-gw
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: agent
      ports:
        - {protocol: TCP, port: 8080}
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: stub
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: stub-from-egress-gw
  namespace: $EGR
spec:
  podSelector:
    matchLabels:
      app: stub
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: egress-gw
      ports:
        - {protocol: TCP, port: 8080}
YAML
} > egress.yaml
run <<'CMD'
kubectl apply -f egress.yaml 2>&1 | grep -E 'deployment|pod/|networkpolicy|service/'; kubectl wait --for=condition=Available deployment/egress-gw deployment/stub -n p12-09-egress --timeout=300s; kubectl wait --for=condition=Ready pod/agent -n p12-09-egress --timeout=300s
CMD

echo '## step 21: the agent can reach the allowed host only through the gateway'
run <<'CMD'
kubectl exec -i -n p12-09-egress agent -- python -I - http://llm-api.p12-09-egress.svc.cluster.local/v1/chat --timeout 6 < probe.py
CMD
expect '^no answer' 'the agent cannot connect to the upstream directly'
run <<'CMD'
kubectl exec -i -n p12-09-egress agent -- python -I - http://llm-api.p12-09-egress.svc.cluster.local/v1/chat --proxy http://egress-gw:8080 < probe.py
CMD
expect '^200 .*llm-api' 'the allowed host answers through the egress gateway'
echo '## step 21, continued (deliberate: a host that is not on the list, then a loop)'
run <<'CMD'
kubectl exec -i -n p12-09-egress agent -- python -I - http://exfil.p12-09-egress.svc.cluster.local/steal --proxy http://egress-gw:8080 < probe.py
CMD
expect '^403 egress to this host' 'a host off the list is refused by name'
run <<'CMD'
kubectl exec -i -n p12-09-egress agent -- python -I - http://llm-api.p12-09-egress.svc.cluster.local/v1/chat --proxy http://egress-gw:8080 --repeat 12 < probe.py
CMD
expect '429' 'a loop of calls is cut off by the request cap'
run <<'CMD'
kubectl logs deploy/egress-gw -n p12-09-egress | grep '^"' | sort | uniq -c
CMD

echo '## step 22: clean up'
run <<'CMD'
kubectl delete ns p12-09-llm p12-09-client p12-09-egress --wait=false; kubectl delete validatingadmissionpolicybinding p12-09-model-serving; kubectl delete validatingadmissionpolicy p12-09-model-serving
CMD
have_cluster=0

if [ "$fail" = 0 ]; then echo "all checks passed in ${SECONDS}s"; else echo "some checks failed"; fi
exit $fail
