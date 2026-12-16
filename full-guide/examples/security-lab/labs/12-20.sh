#!/usr/bin/env bash
# Chapter 12.20: bringing a GPU node into service: drivers, toolkit, acceptance and sharing. Tier A (kind).
#
# What it shows. Part A needs no cluster. crane (pinned, checked against the checksum the release
# publishes) reads the configs of three nvidia/cuda tags, config only, no layer is pulled. A version
# matrix script evaluates each image's NVIDIA_REQUIRE_CUDA against a made-up fleet inventory, a second
# check flags toolkit versions affected by five published CVEs (a selection, from NVIDIA's bulletins), and a
# sizing script picks the smallest MIG profile that holds a model. All three have unit tests, and one
# step breaks the matrix script on purpose to show the tests notice. Part B builds a kind cluster of
# its own, p12-20-node (one control plane, one worker). The worker joins with the taint
# gpu.example.com/unvalidated. 12.11's fake device plugin advertises three GPUs that do not exist and
# Kueue v0.21.1 admits the validation Job through a flavor that tolerates the taint. The Job runs four
# gloo ranks (two Pods, two processes each) that sweep all-reduce up to 64 MiB and compute algbw and busbw.
# A stand-in controller script reads the result: on a pass it removes the taint and labels the node, on
# a fail it cordons the node and records an Event. Then the sharing part: time-slicing replicas through
# the fake plugin, MIG-style names through a node status patch, Kueue flavors and quotas over those
# names, a per-tenant cost script, and the footprint of the cluster.
#
# What it creates. Only the kind cluster p12-20-node (its own kubeconfig file, etcd with unsafe-no-fsync
# because the lab cluster is disposable and the lab host's disk is slow: never set it on a cluster whose
# data you need) and two local images. Namespaces: p12-20-plugin (enforce privileged, because the fake
# plugin runs as root and mounts the kubelet's device-plugins directory from the host; audit and warn
# restricted; registry entry in security/namespace-exceptions.yaml), and p12-20-kueue, p12-20-val,
# p12-20-team-a and p12-20-team-b (restricted; the last three each with a ServiceAccount, no token mounted, and a
# default-deny NetworkPolicy; the Kueue namespace has none, as in lab 12-16, because the controller needs the API
# server and the webhooks). Workloads carry the authoring spec's section 1 baseline. Every namespace is p12-20-*, except one Event the
# stand-in controller writes into default, where a Node's Events live. Everything is
# removed at the end and again on exit. It runs only against the kind cluster it creates (the kubectl
# context must start with kind-), and nothing here reaches a cloud account.
#
# The Pod Security default is the one of examples/security-lab/kind/. The node image is Kubernetes
# v1.37.0. kind, kubectl, helm and crane are downloaded at a pinned release and checked against the
# SHA-256 each project publishes; the Kueue chart is checked against its pinned SHA-256. Third-party
# images are pinned by digest. The torch image is built from 12.12's recipe and requirements.
#
# It builds images and runs docker exec on nodes, so it refuses a remote Docker engine. Run it with
# bash; the file is not marked executable. The steps that fail on purpose are labelled "deliberate".
# Every number about a GPU is an input or a stand-in: nothing here touches a GPU.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 CRANE_V=v0.22.1 KUEUE_V=0.21.1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
KUEUE_TAG='v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb' # index digest of v0.21.1
KUEUE_CHART_SHA=10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
PYBASE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
# The nvidia/cuda indexes read in Part A, by digest (the tag is in the name).
CUDA_IMAGES="12.4.1-base-ubuntu22.04@sha256:0f6bfcbf267e65123bcc2287e2153dedfc0f24772fb5ce84afe16ac4b2fada95
12.9.1-base-ubuntu24.04@sha256:29e5e3425e2e0f5a4e97c9fb4695ba4887cd78210a43cf94c3bcafc6ab01c5e6
13.5.1-base-ubuntu24.04@sha256:57861610a87ffeb3848e414cf2ca3acf4c634298fce6af15ddaca0fae3420a43"
FAKE=p12-20/fakegpu:lab GLOO=p12-20/gloo:dev
C=p12-20-node W=$C-worker CP=$C-control-plane
NSP=p12-20-plugin NSK=p12-20-kueue NSV=p12-20-val NSA=p12-20-team-a NSB=p12-20-team-b
TAINT=gpu.example.com/unvalidated

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
LABS="$REPO/full-guide/examples/security-lab/labs"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
SRC="$REPO/full-guide/examples/security-lab/fake-device-plugin"
[ -f "$PSA" ] && [ -f "$SRC/main.go" ] && [ -f "$LABS/12-12-requirements.txt" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin cfg gloo
export PATH="$work/bin:$PATH" KUBECONFIG="$work/kubeconfig" HELM_CONFIG_HOME="$work/helm/config" HELM_CACHE_HOME="$work/helm/cache" HELM_DATA_HOME="$work/helm/data"
CREATED=
cleanup() {
  [ -n "$CREATED" ] && kind delete cluster --name "$C" >/dev/null 2>&1
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  docker rmi "$FAKE" "$GLOO" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
SAMPLER=
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea CRANE_SHA=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0 CRANE_OS=Linux_x86_64 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d CRANE_SHA=898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110 CRANE_OS=Linux_arm64 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a CRANE_SHA=2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb CRANE_OS=Darwin_arm64 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 HELM_SHA=cf850a81b908f8eef0331e6b18776da2767bcac639ca84472311dad20008495c CRANE_SHA=6fedd06a648c11335f0e8b9547e4783002c30e9336047fec292942cd518bb799 CRANE_OS=Darwin_x86_64 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST [MATCH]: download, then compare the file with the pin and the pin
# with the checksum the project publishes (the first field of the line that names MATCH, or of the first line).
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(curl -fsSL --retry 3 "$4" | grep -F -- "${6:-}" | head -n 1 | awk '{print $1}')
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

echo '## part A: no cluster. Images, drivers and toolkit versions, read as data'
echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
get "crane $CRANE_V" "https://github.com/google/go-containerregistry/releases/download/$CRANE_V/go-containerregistry_$CRANE_OS.tar.gz" "$CRANE_SHA" "https://github.com/google/go-containerregistry/releases/download/$CRANE_V/checksums.txt" crane.tgz "go-containerregistry_$CRANE_OS.tar.gz" || exit 2
tar -xzf helm.tgz --strip-components=1 -C bin "$os-$arch/helm" && tar -xzf crane.tgz -C bin crane && chmod +x bin/kind bin/kubectl bin/helm bin/crane || exit 2
curl -fsSL --retry 3 -o "kueue-$KUEUE_V.tgz" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz"
[ "$(sha256_of kueue-$KUEUE_V.tgz)" = "$KUEUE_CHART_SHA" ] && echo "kueue chart $KUEUE_V: sha256 ${KUEUE_CHART_SHA:0:16}... matches the pin" || { echo "kueue chart: CHECKSUM MISMATCH"; exit 2; }
kind get clusters 2>/dev/null | grep -qx "$C" && { echo "refusing to run: a kind cluster named $C already exists; delete it first" >&2; exit 2; }
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short; crane version
CMD

echo '## step 2: crane reads the config of three nvidia/cuda images, by index digest, without pulling a layer'
echo "$CUDA_IMAGES" >images.txt
while read -r ref; do
  tag=${ref%@*}
  crane config --platform linux/amd64 "nvidia/cuda@${ref#*@}" >"cfg/$tag.json" 2>"cfg/$tag.err" || { echo "crane config failed for $tag"; cat "cfg/$tag.err"; }
done <images.txt
cat >show.py <<'PY'
import json, sys
for path in sys.argv[1:]:
    c = json.load(open(path))["config"]
    env = dict(e.split("=", 1) for e in c["Env"])
    req = env["NVIDIA_REQUIRE_CUDA"].split()
    print(path.split("/")[-1][:-5])
    print(f"  CUDA_VERSION={env['CUDA_VERSION']} NVIDIA_VISIBLE_DEVICES={env['NVIDIA_VISIBLE_DEVICES']} NVIDIA_DRIVER_CAPABILITIES={env['NVIDIA_DRIVER_CAPABILITIES']} User={c.get('User') or '(root)'}")
    print(f"  NVIDIA_REQUIRE_CUDA: {len(req)} clauses; first {req[0]}; second {req[1]}")
PY
run <<'CMD'
python3 show.py cfg/*.json
CMD

echo '## step 3: the version matrix script, and its tests'
cat >matrix.py <<'PY'
#!/usr/bin/env python3
"""Which node can start which image, and which toolkit is exposed to which CVE.

matrix.py images DIR INVENTORY   one row per node, one column per image config in DIR; exit 1 if any cell is BLOCKED
matrix.py toolkit INVENTORY      one line per node and CVE; exit 1 if any node is exposed
The grammar is NVIDIA's: space-separated clauses are ORed, comma-separated terms inside a clause are ANDed."""
import csv, glob, json, operator, os, re, sys

OPS = {">=": operator.ge, "<=": operator.le, ">": operator.gt, "<": operator.lt, "=": operator.eq}

def ver(s):
    return tuple(int(x) for x in s.split("."))

def term(t, node):
    m = re.fullmatch(r"(cuda|driver|brand)(>=|<=|>|<|=)(\S+)", t)
    if not m:
        raise ValueError(f"cannot read the constraint term {t!r}")
    key, op, val = m.groups()
    if key == "brand":
        return OPS[op](node["brand"], val)
    return OPS[op](ver(node[key]), ver(val))

def check(req, node):
    """('native' | 'branch' | 'BLOCKED') for a node against an NVIDIA_REQUIRE_CUDA value."""
    for i, clause in enumerate(req.split()):
        if all(term(t, node) for t in clause.split(",")):
            return "native" if i == 0 else "branch"
    return "BLOCKED"

# Ranges are from NVIDIA's bulletins (github.com/NVIDIA/product-security: a_id 5582, 5659 and 5850) and, for
# CVE-2025-23359, its CNA record. CVE-2024-0132 and CVE-2025-23359 do not touch CDI mode; CVE-2025-23266 and
# CVE-2025-23267 touch CDI mode only before 1.17.5; CVE-2026-24260 has no CDI exemption.
def exposed(cve, tk, mode):
    v = ver(tk)
    if cve == "CVE-2024-0132":
        return v <= ver("1.16.1") and mode != "cdi"
    if cve == "CVE-2025-23359":
        return v <= ver("1.17.3") and mode != "cdi"
    if cve == "CVE-2025-23266":
        return v <= ver("1.17.7") and (mode != "cdi" or v < ver("1.17.5"))
    if cve == "CVE-2025-23267":
        return v <= ver("1.17.7") and (mode != "cdi" or v < ver("1.17.5"))
    if cve == "CVE-2026-24260":
        return v <= ver("1.19.0")
    raise ValueError(cve)

CVES = ("CVE-2024-0132", "CVE-2025-23359", "CVE-2025-23266", "CVE-2025-23267", "CVE-2026-24260")

def main(argv):
    if argv[0] == "images":
        nodes = list(csv.DictReader(open(argv[2])))
        cfgs = {}
        for p in sorted(glob.glob(os.path.join(argv[1], "*.json"))):
            env = dict(e.split("=", 1) for e in json.load(open(p))["config"]["Env"])
            cfgs[env["CUDA_VERSION"]] = env["NVIDIA_REQUIRE_CUDA"]
        print("%-8s %-11s %-5s %-8s" % ("node", "driver", "cuda", "brand") + "".join(f" image {v:<7}" for v in cfgs))
        bad = 0
        for n in nodes:
            cells = [check(r, n) for r in cfgs.values()]
            bad += cells.count("BLOCKED")
            print("%-8s %-11s %-5s %-8s" % (n["node"], n["driver"], n["cuda"], n["brand"]) + "".join(f" {c:<13}" for c in cells))
        return 1 if bad else 0
    bad = 0
    for n in csv.DictReader(open(argv[1])):
        hits = [c for c in CVES if exposed(c, n["toolkit"], n["mode"])]
        bad += len(hits)
        print("%-8s toolkit %-7s %-6s %s" % (n["node"], n["toolkit"], n["mode"], ("EXPOSED " + " ".join(hits)) if hits else "no listed CVE applies"))
    return 1 if bad else 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PY
cat >test_matrix.py <<'PY'
import unittest
from matrix import check, exposed, term, ver

R = "cuda>=12.9 brand=tesla,driver>=535,driver<536 brand=tesla,driver>=550,driver<551"
N = dict(driver="535.104.05", cuda="12.2", brand="tesla")

class T(unittest.TestCase):
    def test_native_first_clause(self):
        self.assertEqual(check(R, {**N, "cuda": "12.9"}), "native")
    def test_branch_clause_is_an_or(self):
        self.assertEqual(check(R, N), "branch")
        self.assertEqual(check(R, {**N, "driver": "550.54.15"}), "branch")
    def test_terms_in_a_clause_are_an_and(self):
        self.assertEqual(check(R, {**N, "driver": "545.23.08"}), "BLOCKED")
        self.assertEqual(check(R, {**N, "brand": "geforce"}), "BLOCKED")
    def test_versions_compare_as_numbers(self):
        self.assertTrue(ver("535.104.05") >= ver("535") and ver("535.104.05") < ver("536"))
        self.assertTrue(ver("12.10") > ver("12.9"))
    def test_unreadable_term_is_an_error(self):
        with self.assertRaises(ValueError):
            term("arch=sm_90", N)
    def test_cve_rules(self):
        self.assertTrue(exposed("CVE-2024-0132", "1.16.1", "legacy"))
        self.assertFalse(exposed("CVE-2024-0132", "1.16.2", "legacy"))
        self.assertFalse(exposed("CVE-2024-0132", "1.16.1", "cdi"))
        self.assertTrue(exposed("CVE-2025-23266", "1.17.7", "legacy"))
        self.assertTrue(exposed("CVE-2025-23266", "1.17.4", "cdi"))
        self.assertFalse(exposed("CVE-2025-23266", "1.17.5", "cdi"))
        self.assertFalse(exposed("CVE-2025-23266", "1.17.8", "legacy"))
    def test_cve_rules_of_2025_and_2026(self):
        self.assertTrue(exposed("CVE-2025-23267", "1.17.7", "legacy"))
        self.assertFalse(exposed("CVE-2025-23267", "1.17.5", "cdi"))
        self.assertFalse(exposed("CVE-2025-23267", "1.17.8", "legacy"))
        self.assertTrue(exposed("CVE-2026-24260", "1.19.0", "cdi"))
        self.assertTrue(exposed("CVE-2026-24260", "1.17.8", "legacy"))
        self.assertFalse(exposed("CVE-2026-24260", "1.19.1", "legacy"))
        self.assertFalse(exposed("CVE-2026-24260", "1.20.1", "cdi"))

if __name__ == "__main__":
    unittest.main()
PY
cat >inventory.csv <<'CSV'
node,driver,cuda,brand,toolkit,mode
gpu-a,535.104.05,12.2,tesla,1.16.1,legacy
gpu-b,550.54.15,12.4,tesla,1.17.4,cdi
gpu-c,570.124.06,12.8,tesla,1.17.7,legacy
gpu-d,575.57.08,12.9,tesla,1.18.2,cdi
dev-e,535.104.05,12.2,geforce,1.20.1,cdi
CSV
run <<'CMD'
python3 -m unittest -v test_matrix 2>&1 | tail -n 12
CMD
echo 'the inventory is made up: the driver and its CUDA version follow the CUDA release notes (Table 4), the rest is an input'
run <<'CMD'
python3 matrix.py images cfg inventory.csv; echo "exit=$?"
CMD
check "gpu-a (branch 535) passes the 13.5.1 image through a branch clause and gpu-b (branch 550) is blocked" bash -c "python3 matrix.py images cfg inventory.csv | awk '\$1==\"gpu-a\"{a=\$NF} \$1==\"gpu-b\"{b=\$NF} END{exit !(a==\"branch\" && b==\"BLOCKED\")}'"
check "the GeForce node is blocked for the 12.9.1 and 13.5.1 images" bash -c "python3 matrix.py images cfg inventory.csv | grep -E '^dev-e ' | grep -o BLOCKED | wc -l | grep -qx 2"

echo '## step 4: the toolkit versions of the inventory against the five container-toolkit CVEs'
run <<'CMD'
python3 matrix.py toolkit inventory.csv; echo "exit=$?"
CMD

echo '## step 5 (deliberate): a matrix script that ANDs the clauses instead of ORing them fails its own tests'
mkdir mutant
sed 's/if all(term(t, node) for t in clause.split(","))/if all(term(t, node) for t in req.replace(" ", ",").split(","))/' matrix.py >mutant/matrix.py
cp test_matrix.py mutant/
run <<'CMD'
(cd mutant && python3 -m unittest test_matrix 2>&1 | grep -E '^(FAIL|Ran|FAILED|OK)')
CMD

echo '## step 6: the smallest MIG profile that holds a model (12.13'"'"'s arithmetic), as a script'
cat >fit.py <<'PY'
#!/usr/bin/env python3
"""Smallest A100-40GB MIG profile whose nominal memory holds weights, KV cache and a margin.
The profile sizes are the names' GB figures (MIG user guide); usable memory is lower, so read it with nvidia-smi."""
import argparse, sys
PROFILES = [("1g.5gb", 5), ("1g.10gb", 10), ("2g.10gb", 10), ("3g.20gb", 20), ("4g.20gb", 20), ("7g.40gb", 40)]
def need_gib(params, bytes_per_param, layers, kv_heads, head_dim, tokens, margin):
    weights = params * bytes_per_param
    kv_per_token = 2 * layers * kv_heads * head_dim * 2        # key and value, 2 bytes per value
    return (weights + kv_per_token * tokens) * (1 + margin) / 2**30
def pick(need):
    for name, gb in PROFILES:
        if gb >= need:
            return name
    return None
if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--params", type=int, required=True); p.add_argument("--bytes-per-param", type=float, required=True)
    p.add_argument("--layers", type=int, required=True); p.add_argument("--kv-heads", type=int, required=True)
    p.add_argument("--head-dim", type=int, required=True); p.add_argument("--tokens", type=int, required=True)
    p.add_argument("--margin", type=float, default=0.10)
    a = p.parse_args()
    n = need_gib(a.params, a.bytes_per_param, a.layers, a.kv_heads, a.head_dim, a.tokens, a.margin)
    print(f"needs {n:.2f} GiB with a {a.margin:.0%} margin -> smallest profile: {pick(n)}")
    for name, gb in PROFILES:
        print(f"  {name:8} {gb:>2} GB {'fits' if gb >= n else 'too small'}")
PY
run <<'CMD'
python3 fit.py --params 7615616512 --bytes-per-param 1 --layers 28 --kv-heads 4 --head-dim 128 --tokens 8192
python3 fit.py --params 7615616512 --bytes-per-param 2 --layers 28 --kv-heads 4 --head-dim 128 --tokens 8192 | head -n 1
CMD

echo '## part B: one control plane and one worker; the worker joins unvalidated'
echo '## step 7: build the fake device plugin and the torch image, then create the cluster'
cp "$LABS/12-12-requirements.txt" gloo/requirements.txt
cat >gloo/sweep.py <<'PY'
import datetime, os, resource, sys, time
import torch, torch.distributed as dist
rank, world = int(os.environ["RANK"]), int(os.environ["WORLD_SIZE"])
min_bus = float(os.environ["MIN_BUSBW"])                    # GB/s that the largest size must reach
dist.init_process_group("gloo", init_method=f"tcp://{os.environ['MASTER_ADDR']}:29500", rank=rank, world_size=world,
                        timeout=datetime.timedelta(seconds=180))
factor = 2 * (world - 1) / world                            # the nccl-tests all-reduce factor
for mib in (1, 4, 16, 64):                                  # the sweep stops at 64 MiB
    x = torch.ones(mib * 262144)                            # float32, 262144 elements per MiB
    for _ in range(2):
        dist.all_reduce(x)                                  # warm-up
    dist.barrier(); t0 = time.perf_counter()
    for _ in range(5):
        dist.all_reduce(x)
    dt = (time.perf_counter() - t0) / 5
    alg = mib * 1048576 / dt / 1e9
    bus = alg * factor
    if rank == 0:
        print(f"size {mib:>3} MiB  time {dt * 1e3:8.1f} ms  algbw {alg:6.3f} GB/s  busbw {bus:6.3f} GB/s", flush=True)
ok = bool((x == float(world) ** 7).all())                   # seven all-reduces of ones: every element is world**7
dist.barrier()
passed = ok and bus >= min_bus
if rank == 0:
    print(f"gate: ranks={world} sum_ok={ok} busbw_64MiB={bus:.3f} GB/s min={min_bus:.3f} GB/s -> {'pass' if passed else 'FAIL'}", flush=True)
print(f"rank {rank} peak RSS {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024} MiB", flush=True)
dist.destroy_process_group()
sys.exit(0 if (rank != 0 or passed) else 1)
PY
cat >gloo/rank.sh <<'SH'
#!/bin/sh
# Two ranks per Pod: the Pod's completion index picks which two.
p=""
for k in 0 1; do
  RANK=$((JOB_COMPLETION_INDEX * 2 + k)) python /app/sweep.py &
  p="$p $!"
done
rc=0
for x in $p; do wait "$x" || rc=1; done
exit $rc
SH
cat >gloo/Dockerfile <<DOCKER
FROM $PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \\
 && python -c "import torch, torch.distributed as d; print('torch', torch.__version__, 'gloo', d.is_gloo_available())"
COPY sweep.py rank.sh /app/
USER 65532:65532
DOCKER
run <<'CMD'
docker build -q -t "$FAKE" "$SRC" >/dev/null && echo "built $FAKE"
docker build --progress=plain -t "$GLOO" gloo 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
CMD
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $C
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $PSA, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - {name: unsafe-no-fsync, value: "true"}
  - role: worker
    image: $NODE_IMAGE
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: JoinConfiguration
        nodeRegistration:
          taints:
            - {key: $TAINT, value: "true", effect: NoSchedule}
YAML
CREATED=1
t0=$SECONDS
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >create.log 2>&1 || { tail -8 create.log; exit 1; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo
kind load docker-image "$FAKE" "$GLOO" --name "$C" --nodes "$W" >/dev/null 2>&1
kubectl label node "$W" gpu.example.com/expected-gpus=3 >/dev/null
run <<'CMD'
kubectl get nodes
kubectl get node "$W" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}'
kubectl get node "$W" --show-labels | tr ',' '\n' | grep expected-gpus
CMD

echo '## step 8: five namespaces: the plugin one is privileged and registered, the others are restricted'
sa_np() { # NS: a ServiceAccount without a token and a default-deny NetworkPolicy
cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab, namespace: $1}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $1}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
YAML
}
ns_yaml() { # NS: a restricted namespace with its ServiceAccount and policy
cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
YAML
sa_np "$1"
}
{ for n in $NSV $NSA $NSB; do ns_yaml $n; echo ---; done
cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NSK
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-20-plugin
  labels: {pod-security.kubernetes.io/enforce: privileged, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
YAML
sa_np $NSP
} >namespaces.yaml
run <<'CMD'
kubectl apply -f namespaces.yaml
CMD

echo '## step 9: the fake plugin advertises three GPUs; the DaemonSet tolerates the unvalidated taint (of the lab'"'"'s own workloads only the plugin and the Kueue-admitted validation Pods do)'
plugin_yaml() { # COUNT
cat <<YAML
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: fake-gpu, namespace: $NSP}
spec:
  selector: {matchLabels: {app: fake-gpu}}
  template:
    metadata: {labels: {app: fake-gpu}}
    spec:
      serviceAccountName: lab
      automountServiceAccountToken: false
      nodeSelector: {kubernetes.io/hostname: $W}
      tolerations: [{key: $TAINT, operator: Exists, effect: NoSchedule}]
      securityContext: {runAsUser: 0, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: plugin
          image: $FAKE
          imagePullPolicy: Never
          args: [plugin, -resource=nvidia.com/gpu, -count=$1]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
          volumeMounts: [{name: device-plugins, mountPath: /var/lib/kubelet/device-plugins}]
      volumes: [{name: device-plugins, hostPath: {path: /var/lib/kubelet/device-plugins, type: Directory}}]
YAML
}
plugin_yaml 3 >plugin.yaml
alloc() { kubectl get node "$W" -o jsonpath="{.status.allocatable.$1}" 2>/dev/null; }
run <<'CMD'
kubectl apply -f plugin.yaml
CMD
wait_until 120 eval '[ "$(alloc nvidia\\.com/gpu)" = 3 ]'
run <<'CMD'
kubectl get node "$W" -o jsonpath='capacity {.status.capacity.nvidia\.com/gpu}, allocatable {.status.allocatable.nvidia\.com/gpu}{"\n"}'
CMD

echo '## step 10 (deliberate): a Pod with no toleration cannot land on the unvalidated node'
cat >plain.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: plain, namespace: $NSA}
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $BUSYBOX # busybox 1.36
      command: ["sh", "-c", "ls /dev | grep -c nvidia; env | grep FAKE_GPU; sleep 3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi, nvidia.com/gpu: 1}}
YAML
kubectl apply -f plain.yaml >/dev/null
wait_until 60 eval "kubectl -n $NSA get events --field-selector reason=FailedScheduling -o name | grep -q ."
run <<'CMD'
kubectl -n "$NSA" get pod plain
kubectl -n "$NSA" get events --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}' | cut -c1-210; echo
CMD

echo '## step 11: Kueue, and a flavor that carries the toleration, so only the validation queue can reach the node'
kueue_values() {
cat <<YAML
controllerManager:
  # The worker is tainted unvalidated and the control plane keeps its own taint: Kueue runs on the control plane.
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  manager:
    image:
      tag: $KUEUE_TAG
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["batch/job"]}
    # The Jobs ask for cpu and memory too (the baseline wants requests and limits), but the queues meter only GPUs.
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
YAML
}
kueue_values >values.yaml
helm --kubeconfig "$KUBECONFIG" upgrade --install kueue "kueue-$KUEUE_V.tgz" -n "$NSK" --wait --timeout 5m -f values.yaml >helm.log 2>&1; rc=$?
grep -E '^(NAME|NAMESPACE|STATUS|REVISION|Error)' helm.log
[ $rc = 0 ] || { kubectl -n "$NSK" get pods; kubectl -n "$NSK" logs deploy/kueue-controller-manager --tail=15; exit 1; }
printf 'apiVersion: kueue.x-k8s.io/v1beta2\nkind: ResourceFlavor\nmetadata: {name: p12-20-probe}\n' >probe.yaml
wait_until 120 eval 'kubectl apply --dry-run=server -f probe.yaml' && echo "the Kueue webhooks answer"
cat >validation-queue.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-20-unvalidated}
spec:
  tolerations: [{key: $TAINT, operator: Exists, effect: NoSchedule}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-20-validation}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NSV}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-20-unvalidated, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: validation, namespace: $NSV}
spec: {clusterQueue: p12-20-validation}
YAML
run <<'CMD'
kubectl apply -f validation-queue.yaml
CMD

echo '## step 12: the acceptance identity, and the stand-in for the controller'
cat >accept-rbac.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: acceptance, namespace: $NSV}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-20-acceptance}
rules:
  - {apiGroups: [""], resources: [nodes], verbs: [get, list, patch]}
  - {apiGroups: [""], resources: [events], verbs: [create]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-20-acceptance}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-20-acceptance}
subjects: [{kind: ServiceAccount, name: acceptance, namespace: $NSV}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: acceptance, namespace: $NSV}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods, pods/log], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: acceptance, namespace: $NSV}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: acceptance}
subjects: [{kind: ServiceAccount, name: acceptance, namespace: $NSV}]
YAML
cat >accept-node.sh <<'SH'
#!/usr/bin/env bash
# STAND-IN for the acceptance controller (a Node Health Check rule, a Cluster API remediation or your own
# operator): one pass for one node. Pass: remove the unvalidated taint and label the node with the date.
# Fail: cordon the node and record an Event, which is the ticket.  accept-node.sh NODE JOB
NODE=$1 JOB=$2; NS=p12-20-val; K="kubectl --as=system:serviceaccount:$NS:acceptance"
want=$($K get node "$NODE" -o jsonpath='{.metadata.labels.gpu\.example\.com/expected-gpus}')
have=$($K get node "$NODE" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')
for i in $(seq 1 120); do
  st=$($K -n $NS get job "$JOB" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')
  case "$st" in *Complete*|*Failed*) break ;; esac; sleep 5
done
gate=$($K -n $NS logs -l "job-name=$JOB" --tail=-1 --prefix=false 2>/dev/null | grep '^gate:' | head -n 1)
reason=""
[ "$have" = "$want" ] || reason="device check: the node advertises $have GPUs, the inventory says $want"
case "$st" in *Complete*) ;; *) reason="${reason:+$reason; }${gate:-no gate line: the Job ended $st}" ;; esac
if [ -z "$reason" ]; then
  $K taint node "$NODE" "gpu.example.com/unvalidated-"
  $K label node "$NODE" "gpu.example.com/validated-on=$(date -u +%F)" --overwrite
  echo "$NODE: validated ($gate)"
else
  $K cordon "$NODE"
  uid=$($K get node "$NODE" -o jsonpath='{.metadata.uid}')
  $K create -f - <<EOF
apiVersion: v1
kind: Event
metadata: {generateName: acceptance-, namespace: default}
involvedObject: {apiVersion: v1, kind: Node, name: $NODE, uid: $uid}
type: Warning
reason: AcceptanceFailed
message: "$reason"
source: {component: accept-node}
EOF
  echo "$NODE: cordoned ($reason)"
fi
SH
run <<'CMD'
kubectl apply -f accept-rbac.yaml
kubectl auth can-i patch nodes --as=system:serviceaccount:$NSV:acceptance 2>/dev/null
kubectl auth can-i delete nodes --as=system:serviceaccount:$NSV:acceptance 2>/dev/null
kubectl auth can-i create pods -n $NSV --as=system:serviceaccount:$NSV:acceptance
CMD

echo '## step 13: the validation Job: four ranks, two Pods with two processes each, a service and a policy for them'
cat >val-net.yaml <<YAML
apiVersion: v1
kind: Service
metadata: {name: val, namespace: $NSV}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: val}
  ports: [{name: rendezvous, port: 29500}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-ranks, namespace: $NSV}
spec:
  podSelector: {matchLabels: {app: val}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: val}}}]
  egress:
    - to: [{podSelector: {matchLabels: {app: val}}}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
YAML
val_job() { # NAME MIN_BUSBW
cat <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $1
  namespace: $NSV
  labels: {kueue.x-k8s.io/queue-name: validation}
spec:
  suspend: true
  completionMode: Indexed
  completions: 2
  parallelism: 2
  backoffLimit: 0
  template:
    metadata:
      labels: {app: val}
    spec:
      subdomain: val
      restartPolicy: Never
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: ranks
          image: $GLOO
          imagePullPolicy: Never
          command: ["sh", "/app/rank.sh"]
          env:
            - {name: HOME, value: /tmp}
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: WORLD_SIZE, value: "4"}
            - {name: MASTER_ADDR, value: "$1-0.val"}
            - {name: GLOO_SOCKET_IFNAME, value: eth0}
            - {name: MIN_BUSBW, value: "$2"}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 500m, memory: 768Mi}, limits: {memory: 1Gi, nvidia.com/gpu: 1}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
run <<'CMD'
kubectl apply -f val-net.yaml
CMD
# Sample the node containers' memory every 4 seconds while the ranks run, for the footprint step.
( while :; do docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CP" "$W" >>mem.samples 2>/dev/null; sleep 4; done ) &
SAMPLER=$!
runjob() { # NAME MIN_BUSBW: submit the Job through the queue and wait until it ends
  val_job "$1" "$2" >"$1.yaml"; kubectl apply -f "$1.yaml" >/dev/null
  wait_until 400 eval "kubectl -n $NSV get job $1 -o jsonpath='{.status.conditions[*].type}' | grep -qE 'Complete|Failed'"
}

echo '## step 14: a first run with no threshold records this node'"'"'s busbw, which stands in for the fleet'"'"'s baseline for the node class'
runjob val-baseline 0
run <<'CMD'
kubectl -n "$NSV" get workload -o custom-columns=NAME:.metadata.name,QUEUE:.spec.queueName,ADMITTED:.status.admission.clusterQueue
kubectl -n "$NSV" get pods -l app=val -o jsonpath='{range .items[*]}{.spec.nodeName}{" tolerates "}{.spec.tolerations[?(@.key=="gpu.example.com/unvalidated")].key}{"\n"}{end}'
kubectl -n "$NSV" logs -l job-name=val-baseline --tail=-1 --prefix=false | grep -E '^(size|gate)'
CMD
BASE=$(kubectl -n "$NSV" logs -l job-name=val-baseline --tail=-1 --prefix=false 2>/dev/null | sed -n 's/^gate:.*busbw_64MiB=\([0-9.]*\) .*/\1/p' | head -n 1)
MINPASS=$(python3 -c "print(round(0.5 * float('${BASE:-0}'), 3))")
MINFAIL=$(python3 -c "print(round(4 * float('${BASE:-0}'), 3))")
echo "baseline busbw ${BASE:-?} GB/s; the pass threshold is half of it ($MINPASS) and the failing threshold is four times it ($MINFAIL)"
echo

echo '## step 15: the gated run passes, the controller untaints and labels the node'
runjob val-gate "$MINPASS"
run <<'CMD'
kubectl -n "$NSV" logs -l job-name=val-gate --tail=-1 --prefix=false | grep -E '^(size|gate|rank)' | sort
bash accept-node.sh "$W" val-gate
kubectl get node "$W" -o jsonpath='taints: {.spec.taints}{"\n"}validated-on: {.metadata.labels.gpu\.example\.com/validated-on}{"\n"}'
CMD
kill "$SAMPLER" 2>/dev/null; SAMPLER=
check "the validation Job passed" test "$(kubectl -n $NSV get job val-gate -o jsonpath='{.status.succeeded}')" = 2
check "the node has no unvalidated taint left" test -z "$(kubectl get node $W -o jsonpath='{.spec.taints}')"

echo '## step 16: the node takes work: the plain Pod from step 10 schedules, and a Pod with no GPU request sees no /dev/nvidia*'
wait_until 90 eval "kubectl -n $NSA get pod plain -o jsonpath='{.status.phase}' | grep -qx Running"
cat >nogpu.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: nogpu, namespace: $NSA}
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $BUSYBOX # busybox 1.36
      command: ["sh", "-c", "sleep 3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
YAML
kubectl apply -f nogpu.yaml >/dev/null
wait_until 90 eval "kubectl -n $NSA get pod nogpu -o jsonpath='{.status.phase}' | grep -qx Running"
run <<'CMD'
kubectl -n "$NSA" get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
kubectl -n "$NSA" logs plain
kubectl -n "$NSA" exec nogpu -- sh -c 'ls /dev | grep -c nvidia || true'
CMD
echo 'on this node the second count is 0 because there is no GPU at all; the check means something only on a real GPU node'
kubectl -n "$NSA" delete pod plain nogpu --now --wait=true >/dev/null

echo '## step 17: sharing. The device plugin config (the real schema) says 4 replicas; the fake plugin advertises what that config would'
cat >cfg/time-slicing.yaml <<'YAML'
version: v1
sharing:
  timeSlicing:
    renameByDefault: false
    failRequestsGreaterThanOne: true
    resources:
      - name: nvidia.com/gpu
        replicas: 4
YAML
cat >cfg/layout.txt <<'TXT'
the node is stood in for as three A100-40GB cards, migStrategy: mixed
  GPU 0   whole, time-sliced by the config above      -> nvidia.com/gpu          1 x 4 replicas = 4
  GPU 1   MIG, seven 1g.5gb instances (documented max) -> nvidia.com/mig-1g.5gb   7
  GPU 2   MIG, two 3g.20gb instances (documented max)  -> nvidia.com/mig-3g.20gb  2
TXT
REPLICAS=$(sed -n 's/^ *replicas: *//p' cfg/time-slicing.yaml)
run <<'CMD'
cat cfg/time-slicing.yaml cfg/layout.txt
CMD
echo '## step 18: a layout change needs a free GPU: cordon and drain, change the advertisement, uncordon (on a real node the MIG manager stops the operator'"'"'s GPU operands but does not drain tenant Pods: cordon and drain first, as here)'
WHOLE=1 # GPU 0 is the only card the replicas apply to
plugin_yaml $((WHOLE * REPLICAS)) >plugin-sliced.yaml
run <<'CMD'
kubectl cordon "$W"
kubectl drain "$W" --ignore-daemonsets --delete-emptydir-data --timeout=120s 2>&1 | tail -n 2
kubectl apply -f plugin-sliced.yaml
CMD
wait_until 120 eval '[ "$(alloc nvidia\\.com/gpu)" = 4 ]'
kubectl patch node "$W" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1mig-1g.5gb","value":"7"},{"op":"add","path":"/status/capacity/nvidia.com~1mig-3g.20gb","value":"2"},{"op":"add","path":"/status/allocatable/nvidia.com~1mig-1g.5gb","value":"7"},{"op":"add","path":"/status/allocatable/nvidia.com~1mig-3g.20gb","value":"2"}]' >/dev/null
kubectl label node "$W" gpu.example.com/sharing=time-slicing gpu.example.com/mig-strategy=mixed gpu.example.com/expected-gpus=4 --overwrite >/dev/null # the inventory follows the layout
wait_until 60 eval '[ "$(alloc nvidia\\.com/mig-3g\\.20gb)" = 2 ]'
run <<'CMD'
kubectl uncordon "$W"
kubectl get node "$W" -o json | python3 -c 'import json,sys; a=json.load(sys.stdin)["status"]["allocatable"]; [print(k, a[k]) for k in sorted(a) if k.startswith("nvidia.com")]'
CMD
echo 'a changed layout is a changed node: it goes back through validation (the lifecycle in the chapter), which this lab does in step 22'

echo '## step 19: Kueue flavors and quotas over the advertised names, one ClusterQueue per tenant'
cat >sharing-queues.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-20-timesliced}
spec: {nodeLabels: {gpu.example.com/sharing: time-slicing}}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-20-mig-mixed}
spec: {nodeLabels: {gpu.example.com/mig-strategy: mixed}}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-20-team-a}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NSA}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-20-timesliced, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
    - coveredResources: [nvidia.com/mig-1g.5gb]
      flavors: [{name: p12-20-mig-mixed, resources: [{name: nvidia.com/mig-1g.5gb, nominalQuota: 4}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-20-team-b}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NSB}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-20-timesliced, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
    - coveredResources: [nvidia.com/mig-1g.5gb, nvidia.com/mig-3g.20gb]
      flavors: [{name: p12-20-mig-mixed, resources: [{name: nvidia.com/mig-1g.5gb, nominalQuota: 3}, {name: nvidia.com/mig-3g.20gb, nominalQuota: 2}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: shared, namespace: $NSA}
spec: {clusterQueue: p12-20-team-a}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: shared, namespace: $NSB}
spec: {clusterQueue: p12-20-team-b}
YAML
tjob() { # NAME NAMESPACE RESOURCE COUNT
cat <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $1
  namespace: $2
  labels: {kueue.x-k8s.io/queue-name: shared}
spec:
  suspend: true
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $BUSYBOX # busybox 1.36
          command: ["sh", "-c", "trap 'exit 0' TERM; sleep 3600 & wait"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi, "$3": $4}}
YAML
}
{ tjob a-sliced $NSA nvidia.com/gpu 2; echo ---; tjob a-extra $NSA nvidia.com/gpu 1; echo ---; tjob a-mig1 $NSA nvidia.com/mig-1g.5gb 4; echo ---
  tjob a-mig3 $NSA nvidia.com/mig-3g.20gb 1; echo ---; tjob b-sliced $NSB nvidia.com/gpu 1; echo ---
  tjob b-mig1 $NSB nvidia.com/mig-1g.5gb 3; echo ---; tjob b-mig3 $NSB nvidia.com/mig-3g.20gb 2; } >tenant-jobs.yaml
run <<'CMD'
kubectl apply -f sharing-queues.yaml
kubectl apply -f tenant-jobs.yaml
CMD
wait_until 120 eval "[ \"\$(kubectl get pods -A -l job-name --field-selector status.phase=Running --no-headers 2>/dev/null | grep -c p12-20-team)\" = 5 ]"
sleep 5

echo '## step 20: who was admitted: the quotas count names, and a name a queue does not cover is not admitted (deliberate: a-extra and a-mig3)'
run <<'CMD'
kubectl get workloads -A -o custom-columns=NS:.metadata.namespace,JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.admission.clusterQueue
kubectl -n "$NSA" get workload -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="a-mig3")]}{.status.conditions[0].message}{"\n"}{end}' | cut -c1-200
kubectl -n "$NSA" get workload -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].name=="a-extra")]}{.status.conditions[0].message}{"\n"}{end}' | cut -c1-200
kubectl get pods -A -l job-name --field-selector status.phase=Running -o custom-columns=NS:.metadata.namespace,POD:.metadata.generateName,SELECTOR:.spec.nodeSelector
CMD

echo '## step 21: fractional GPUs as a cost per tenant: a script over the running Pods and a stated price'
cat >chargeback.py <<'PY'
#!/usr/bin/env python3
"""USD per hour per tenant namespace, from the Pods that run now. The price per whole card is an input.
A time-sliced replica costs card/replicas; a MIG instance costs card x compute slices / 7 (the lab's policy, not NVIDIA's).
What nobody holds, including the slice a layout cannot use, is the platform's."""
import json, sys
price, cards, replicas = float(sys.argv[1]), 3, 4
share = {"nvidia.com/gpu": 1 / replicas, "nvidia.com/mig-1g.5gb": 1 / 7, "nvidia.com/mig-3g.20gb": 3 / 7}
pods = json.load(sys.stdin)["items"]
bill, held = {}, 0.0
for p in pods:
    if p["status"].get("phase") != "Running":
        continue
    for c in p["spec"]["containers"]:
        for name, qty in (c["resources"].get("limits") or {}).items():
            if name in share:
                cost = price * share[name] * int(qty)
                bill[p["metadata"]["namespace"]] = bill.get(p["metadata"]["namespace"], 0) + cost
                held += cost
for ns in sorted(bill):
    print(f"{ns:16} {bill[ns]:7.3f} USD/h")
print(f"{'platform':16} {price * cards - held:7.3f} USD/h  (idle replicas and slices, and the 1/7 the two 3g.20gb instances leave unusable)")
print(f"{'node total':16} {price * cards:7.3f} USD/h  ({cards} cards at {price:.2f})")
PY
run <<'CMD'
kubectl get pods -A -l job-name -o json | python3 chargeback.py 1.00
CMD

echo '## step 22 (deliberate): the repaired node goes back to unvalidated, and a run that cannot meet its threshold cordons it with an Event'
run <<'CMD'
kubectl taint node "$W" gpu.example.com/unvalidated=true:NoSchedule --overwrite
kubectl label node "$W" gpu.example.com/validated-on-
CMD
kubectl delete job -n "$NSA" a-sliced a-extra a-mig1 a-mig3 --wait=false >/dev/null; kubectl delete job -n "$NSB" b-sliced b-mig1 b-mig3 --wait=false >/dev/null
runjob val-fail "$MINFAIL"
run <<'CMD'
kubectl -n "$NSV" logs -l job-name=val-fail --tail=-1 --prefix=false | grep -E '^gate'
kubectl -n "$NSV" get job val-fail -o jsonpath='{.status.conditions[?(@.status=="True")].type}{"\n"}'
bash accept-node.sh "$W" val-fail
kubectl get node "$W" -o jsonpath='unschedulable={.spec.unschedulable}{"\n"}'
kubectl get events --field-selector involvedObject.name="$W",reason=AcceptanceFailed -o custom-columns=TYPE:.type,REASON:.reason,MESSAGE:.message
CMD
check "the failing run cordoned the node" test "$(kubectl get node $W -o jsonpath='{.spec.unschedulable}')" = true
check "an Event records the failure" bash -c "kubectl get events --field-selector involvedObject.name=$W,reason=AcceptanceFailed -o name | grep -q ."
check "the acceptance identity cannot delete the node" bash -c "! kubectl auth can-i delete nodes --as=system:serviceaccount:$NSV:acceptance"

echo '## step 23: the footprint: the node containers at their peak during the validation Jobs, then now, and the host memory pressure'
cat >peak.py <<'PY'
import sys
peak = {}
for line in open(sys.argv[1]):
    name, use = line.split()[0], line.split()[1]
    mib = float(use[:-3]) * (1024 if use.endswith("GiB") else 1)
    peak[name] = max(peak.get(name, 0), mib)
for n in sorted(peak):
    print(f"peak {n}: {peak[n]:.1f} MiB")
print(f"peak of the two nodes added: {sum(peak.values()):.1f} MiB (maxima may fall at different moments)")
PY
run <<'CMD'
python3 peak.py mem.samples
CMD
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CP" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
CMD
echo '## step 24: clean up (the cluster, the images and the work directory go with the script)'
echo "checks failed: $FAILS"
