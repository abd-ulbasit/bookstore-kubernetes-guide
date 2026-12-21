#!/usr/bin/env bash
# Chapter 12.22: collectives, parallelism and the GPU fabric: the arithmetic and the Pod. Tier A (kind).
#
# What it shows. Part A needs no cluster and runs stdlib Python 3 only. fabric_calc.py computes the
# nccl-tests bus-bandwidth factors, a ring and a tree cost model, bytes on the wire per training step,
# training memory per parameter under ZeRO stages 0 to 3, FLOPs to wall-clock and MFU, and the pipeline
# bubble. Its unit tests check the numbers against published worked examples (the nccl-tests factors, Table 1
# and the communication volumes of the ZeRO paper, the Llama 3 FLOPs and MFU rows) and against a small
# simulation of a ring all-reduce. Part B runs a gloo all-reduce sweep from 1 KiB to 64 MiB on CPU, over the
# Pod network, as two ranks (two Pods) and then as four ranks (two Pods, two processes each, started by
# torchrun), and computes algbw and busbw with the Part A script. gloo on CPU cannot show NCCL's algorithms,
# NVLink, InfiniBand, RoCE or GPUDirect RDMA: it shows the method. Part C advertises a fake RDMA extended
# resource on the node with a status patch (the documented way to advertise one) and shows which Pod Security
# level a Pod that asks for it, adds IPC_LOCK or uses hostNetwork needs, by admission. Nothing here touches a GPU.
#
# What it creates. It runs only against a kind cluster that is already there (the kubectl context must start
# with kind-) and nothing here reaches a cloud account. Three namespaces: p12-22-ranks (restricted: the rank
# Jobs and the refusals), p12-22-base (enforce baseline, audit and warn restricted, registry entry: it shows what
# baseline refuses) and p12-22-fabric (enforce privileged, audit and warn restricted, registry entry: the one
# place a Pod with IPC_LOCK or hostNetwork is admitted). One image, p12-22/gloo:dev, built from 12.12's
# hash-pinned torch recipe and loaded into the cluster. One node status patch (an extended resource named like
# the Network Operator's, rdma/rdma_shared_device_a, on the node: it is removed again at the end). Every workload
# carries the section 1 baseline and third-party images are pinned by digest. kind and kubectl are downloaded at a
# pinned release and checked against the SHA-256 each project publishes. The steps that fail on purpose are
# labelled "deliberate". Everything is removed at the end and again on exit.
#
# It builds an image and runs docker commands on the kind node, so it refuses a remote Docker engine. Run it with
# bash; the file is not marked executable. Part B reads no GPU number: every bandwidth in it is gloo over a
# Pod network on the CPUs of the machine that runs kind.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
PYBASE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
GLOO=p12-22/gloo:dev
NSR=p12-22-ranks NSB=p12-22-base NSF=p12-22-fabric
RES=rdma/rdma_shared_device_a

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
LABS="$REPO/full-guide/examples/security-lab/labs"
[ -f "$LABS/12-12-requirements.txt" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v python3 >/dev/null 2>&1 || { echo "python3 is not installed" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin gloo
export PATH="$work/bin:$PATH"
HAVE=0 SAMPLER= NODE=
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  if [ "$HAVE" = 1 ]; then
    kubectl delete ns "$NSR" "$NSB" "$NSF" --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl patch node "$NODE" --subresource=status --type=json -p "[{\"op\":\"remove\",\"path\":\"/status/capacity/rdma~1rdma_shared_device_a\"},{\"op\":\"remove\",\"path\":\"/status/allocatable/rdma~1rdma_shared_device_a\"}]" >/dev/null 2>&1
    docker exec "$NODE" crictl rmi "docker.io/$GLOO" >/dev/null 2>&1
  fi
  docker rmi "$GLOO" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_URL DEST: download, then compare the file with the pin and the pin with the
# checksum the project publishes. A mismatch removes the file and the caller exits before the tool is used.
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(curl -fsSL --retry 3 "$4" | head -n 1 | awk '{print $1}')
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... matches the pin and the published file" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

echo '## part A: no cluster. The calculators, and their tests against published figures'
echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl || exit 2
run <<'CMD'
kind version; kubectl version --client | head -1; python3 --version
CMD

cat >fabric_calc.py <<'PY'
#!/usr/bin/env python3
"""Collective cost, bytes on the wire, training memory and wall-clock. Standard library only."""
import argparse, math, sys

# nccl-tests PERFORMANCE.md: busbw = algbw * factor, with n the number of ranks.
FACTOR = {
    "allreduce": lambda n: 2 * (n - 1) / n, "allgather": lambda n: (n - 1) / n,
    "reducescatter": lambda n: (n - 1) / n, "alltoall": lambda n: (n - 1) / n,
    "broadcast": lambda n: 1.0, "reduce": lambda n: 1.0,
}
RING_STEPS = {"allreduce": lambda n: 2 * (n - 1), "allgather": lambda n: n - 1, "reducescatter": lambda n: n - 1}

def factor(coll, n): return FACTOR[coll](n)
def busbw(coll, size, seconds, n): return size / seconds * factor(coll, n)
def ring_time(coll, n, size, link_bw, alpha):
    """Ring: one hop of latency per step, and every rank moves factor * size bytes over its own link."""
    return RING_STEPS[coll](n) * alpha + factor(coll, n) * size / link_bw
def tree_time(n, size, link_bw, alpha):
    """A model of a tree all-reduce: latency grows with log2(n), the bandwidth term is the same as the ring's."""
    return 2 * math.ceil(math.log2(n)) * alpha + factor("allreduce", n) * size / link_bw

def simulate_ring_allreduce(values):
    """values: one list per rank, length divisible by n. Returns (result per rank, elements each rank sent)."""
    n = len(values); m = len(values[0]) // n
    ch = [[v[i * m:(i + 1) * m] for i in range(n)] for v in values]
    sent = [0] * n
    for s in range(n - 1):                                     # reduce-scatter
        msgs = [(r, (r - s) % n, list(ch[r][(r - s) % n])) for r in range(n)]
        for r, c, data in msgs:
            d = (r + 1) % n; ch[d][c] = [a + b for a, b in zip(ch[d][c], data)]; sent[r] += m
    for s in range(n - 1):                                     # all-gather
        msgs = [(r, (r + 1 - s) % n, list(ch[r][(r + 1 - s) % n])) for r in range(n)]
        for r, c, data in msgs:
            ch[(r + 1) % n][c] = data; sent[r] += m
    return [sum(c, []) for c in ch], sent

def dp_wire_bytes(params, grad_bytes, n, stage=0):
    """Bytes one rank sends per step. ZeRO paper: stages 0 to 2 move 2 psi, stage 3 moves 3 psi."""
    return (3 if stage == 3 else 2) * params * grad_bytes * (n - 1) / n
def state_bytes(params, dp, stage, k=12):
    """Model states per GPU, mixed-precision Adam (2 + 2 + k bytes per parameter); activations excluded."""
    w, g, o = 2 * params, 2 * params, k * params
    if stage >= 1: o /= dp
    if stage >= 2: g /= dp
    if stage >= 3: w /= dp
    return w + g + o
def train_flops(params, tokens): return 6 * params * tokens
def wallclock_s(params, tokens, gpus, peak_flops, mfu): return train_flops(params, tokens) / (gpus * peak_flops * mfu)
def mfu_from_tflops(achieved_tflops, peak_tflops): return achieved_tflops / peak_tflops
def mfu_from_tokens(params, tokens_per_s, gpus, peak_flops): return 6 * params * tokens_per_s / (gpus * peak_flops)
def bubble(p, m): return (p - 1) / m

def fit(points, coll, n):
    """Least squares t = alpha + factor * size / B over (size_bytes, seconds) points. Returns (alpha_s, B bytes/s)."""
    xs = [factor(coll, n) * s for s, _ in points]; ys = [t for _, t in points]
    mx, my = sum(xs) / len(xs), sum(ys) / len(ys)
    b = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
    return my - b * mx, 1 / b

def main(argv):
    p = argparse.ArgumentParser(); sub = p.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("factor"); a.add_argument("coll"); a.add_argument("n", type=int)
    a = sub.add_parser("coll"); a.add_argument("coll"); a.add_argument("--n", type=int, required=True); a.add_argument("--size", type=float, required=True)
    a.add_argument("--link-gbs", type=float, required=True); a.add_argument("--alpha-us", type=float, required=True)
    a = sub.add_parser("wire"); a.add_argument("--params", type=float, required=True); a.add_argument("--grad-bytes", type=float, default=2)
    a.add_argument("--dp", type=int, required=True); a.add_argument("--nic-gbps", type=float, required=True)
    a = sub.add_parser("step"); a.add_argument("--params", type=float, required=True); a.add_argument("--tokens-per-gpu", type=float, required=True)
    a.add_argument("--peak-tflops", type=float, required=True); a.add_argument("--mfu", type=float, required=True)
    a.add_argument("--dp", type=int, required=True); a.add_argument("--nic-gbps", type=float, required=True); a.add_argument("--grad-bytes", type=float, default=2)
    a = sub.add_parser("mem"); a.add_argument("--params", type=float, required=True); a.add_argument("--dp", type=int, required=True)
    a = sub.add_parser("train"); a.add_argument("--params", type=float, required=True); a.add_argument("--tokens", type=float, required=True)
    a.add_argument("--gpus", type=int, required=True); a.add_argument("--peak-tflops", type=float, required=True); a.add_argument("--mfu", type=float, required=True)
    a = sub.add_parser("bubble"); a.add_argument("--p", type=int, required=True); a.add_argument("--m", type=int, required=True)
    a = sub.add_parser("fit"); a.add_argument("--n", type=int, required=True)
    x = p.parse_args(argv)
    if x.cmd == "factor": print(f"{x.coll} busbw factor at n={x.n}: {factor(x.coll, x.n):.4f}")
    elif x.cmd == "coll":
        bw = x.link_gbs * 1e9; al = x.alpha_us * 1e-6
        r, t = ring_time(x.coll, x.n, x.size, bw, al), tree_time(x.n, x.size, bw, al)
        print(f"{x.coll} {x.size:.3g} B on {x.n} ranks, {x.link_gbs:g} GB/s per link, {x.alpha_us:g} us per hop")
        print(f"  ring {r * 1e3:10.3f} ms   tree {t * 1e3:10.3f} ms   ideal S/B {x.size / bw * 1e3:10.3f} ms")
    elif x.cmd == "wire":
        for st in (0, 3):
            b = dp_wire_bytes(x.params, x.grad_bytes, x.dp, st); t = b * 8 / (x.nic_gbps * 1e9)
            print(f"  ZeRO stage {st}: {b / 1e9:8.2f} GB sent per rank per step, {t * 1e3:8.1f} ms at {x.nic_gbps:g} Gb/s")
    elif x.cmd == "step":
        comp = 6 * x.params * x.tokens_per_gpu / (x.peak_tflops * 1e12 * x.mfu)
        comm = dp_wire_bytes(x.params, x.grad_bytes, x.dp, 0) * 8 / (x.nic_gbps * 1e9)
        hidden = comp * 2 / 3                                   # the backward pass is about 2/3 of the compute
        print(f"  compute {comp * 1e3:9.1f} ms   gradient all-reduce {comm * 1e3:9.1f} ms   hidden behind backward at most {hidden * 1e3:9.1f} ms")
        print(f"  exposed communication {max(0.0, comm - hidden) * 1e3:9.1f} ms -> {'the network sets the step time' if comm > hidden else 'compute sets the step time'}")
    elif x.cmd == "mem":
        for st in range(4): print(f"  stage {st}: {state_bytes(x.params, x.dp, st) / 1e9:9.2f} GB per GPU at DP={x.dp}")
    elif x.cmd == "train":
        f = train_flops(x.params, x.tokens); s = wallclock_s(x.params, x.tokens, x.gpus, x.peak_tflops * 1e12, x.mfu)
        print(f"  {f:.3g} FLOPs; {s:.3g} s = {s / 86400:.1f} days on {x.gpus} GPUs at {x.mfu:.0%} of {x.peak_tflops:g} TFLOPs")
    elif x.cmd == "bubble": print(f"  bubble fraction (p-1)/m = {bubble(x.p, x.m):.4f} at p={x.p}, m={x.m}")
    elif x.cmd == "fit":
        pts = [tuple(map(float, l.split())) for l in sys.stdin if l.strip()]
        al, bw = fit(pts, "allreduce", x.n)
        print(f"  fit over {len(pts)} sizes at n={x.n}: latency term {al * 1e6:.0f} us, link bandwidth term {bw / 1e9:.3f} GB/s")

if __name__ == "__main__":
    main(sys.argv[1:])
PY
cat >test_fabric_calc.py <<'PY'
import unittest, math
import fabric_calc as fc

class Published(unittest.TestCase):
    def test_nccl_tests_factors(self):                          # PERFORMANCE.md: 2(n-1)/n, (n-1)/n, 1
        self.assertEqual(fc.factor("allreduce", 2), 1.0)
        self.assertEqual(fc.factor("allreduce", 4), 1.5)
        self.assertEqual(fc.factor("allreduce", 8), 1.75)
        self.assertEqual(fc.factor("allgather", 4), 0.75)
        self.assertEqual(fc.factor("reducescatter", 8), 0.875)
        self.assertEqual(fc.factor("alltoall", 4), 0.75)
        self.assertEqual(fc.factor("broadcast", 8), 1.0)
    def test_two_ranks_busbw_is_algbw(self):
        self.assertEqual(fc.busbw("allreduce", 1e9, 0.5, 2), 1e9 / 0.5)
    def test_zero_table_1_7_5b(self):                          # ZeRO paper Table 1, Psi = 7.5B, GB = 1e9 bytes
        for dp, want in ((1, (120, 120, 120)), (4, (120, 41.3, 30)), (16, (120, 21.6, 7.5)), (64, (120, 16.6, 1.88))):
            got = [fc.state_bytes(7.5e9, dp, st) / 1e9 for st in (0, 2, 3)]
            for g, w in zip(got, want): self.assertAlmostEqual(g, w, delta=0.06)
        self.assertAlmostEqual(fc.state_bytes(7.5e9, 64, 1) / 1e9, 31.4, delta=0.05)
        self.assertAlmostEqual(fc.state_bytes(7.5e9, 4, 1) / 1e9, 52.5, delta=0.05)
    def test_zero_table_1_larger_models(self):
        self.assertAlmostEqual(fc.state_bytes(128e9, 64, 1) / 1e9, 536, delta=0.5)
        self.assertAlmostEqual(fc.state_bytes(128e9, 64, 2) / 1e9, 284, delta=0.5)
        self.assertAlmostEqual(fc.state_bytes(1e12, 1024, 3) / 1e9, 15.6, delta=0.05)
    def test_gpt2_16_bytes_per_parameter(self):                # "at least 24 GB" for 1.5B parameters
        self.assertEqual(fc.state_bytes(1.5e9, 1, 0), 24e9)
    def test_zero_communication_ratio(self):                   # 2 psi against 3 psi: "1.5x compared to the baseline"
        self.assertAlmostEqual(fc.dp_wire_bytes(1e9, 2, 64, 3) / fc.dp_wire_bytes(1e9, 2, 64, 0), 1.5)
        self.assertEqual(fc.dp_wire_bytes(1e9, 2, 64, 2), fc.dp_wire_bytes(1e9, 2, 64, 0))
    def test_llama3_flops(self):                               # 405B on 15.6T tokens: "3.8 x 10^25 FLOPs"
        self.assertAlmostEqual(fc.train_flops(405e9, 15.6e12) / 3.8e25, 1.0, delta=0.01)
    def test_llama3_table_4_mfu(self):                         # TFLOPs per GPU -> BF16 MFU, H100 dense 1979/2
        for tflops, printed in ((430, 0.43), (400, 0.41), (380, 0.38)):
            self.assertAlmostEqual(fc.mfu_from_tflops(tflops, 1979 / 2), printed, delta=0.01)
    def test_mfu_two_ways_agree(self):
        tps = 1e6; gpus = 1000; peak = 989.5e12; p = 70e9
        self.assertAlmostEqual(fc.mfu_from_tokens(p, tps, gpus, peak), 6 * p * tps / (gpus * peak))
        self.assertAlmostEqual(fc.wallclock_s(p, 2e12, gpus, peak, 0.4) * 0.4 * gpus * peak / (6 * p * 2e12), 1.0, places=9)
    def test_bubble_formula(self):                             # Megatron-LM: (p-1)/m
        self.assertEqual(fc.bubble(1, 8), 0.0)
        self.assertEqual(fc.bubble(4, 16), 3 / 16)

class Model(unittest.TestCase):
    def test_ring_simulation_moves_the_factor(self):
        for n in (2, 3, 4, 8):
            vals = [[float(r + 1)] * (n * 5) for r in range(n)]
            out, sent = fc.simulate_ring_allreduce(vals)
            self.assertTrue(all(o == [float(n * (n + 1) // 2)] * (n * 5) for o in out))
            self.assertTrue(all(abs(s - fc.factor("allreduce", n) * n * 5) < 1e-9 for s in sent), (n, sent))
    def test_small_message_tree_wins_large_message_ties(self):
        self.assertLess(fc.tree_time(1024, 1e3, 50e9, 5e-6), fc.ring_time("allreduce", 1024, 1e3, 50e9, 5e-6))
        big = 8e9
        self.assertAlmostEqual(fc.tree_time(8, big, 50e9, 5e-6) / fc.ring_time("allreduce", 8, big, 50e9, 5e-6), 1.0, delta=0.001)
    def test_fit_recovers_alpha_and_bandwidth(self):
        pts = [(s, 40e-6 + fc.factor("allreduce", 4) * s / 2e9) for s in (1e3, 1e5, 1e6, 1e7, 6e7)]
        al, bw = fc.fit(pts, "allreduce", 4)
        self.assertAlmostEqual(al, 40e-6, delta=1e-9); self.assertAlmostEqual(bw, 2e9, delta=1.0)

if __name__ == "__main__":
    unittest.main()
PY
echo '## step 2: the tests: each number is checked against a published figure or a simulation'
run <<'CMD'
python3 -m unittest -v test_fabric_calc 2>&1 | tail -n 22
CMD
run <<'CMD'
python3 fabric_calc.py factor allreduce 2; python3 fabric_calc.py factor allreduce 4; python3 fabric_calc.py factor allgather 4
CMD

echo '## step 3: collective cost, bytes on the wire per step, and training memory and wall-clock (worked examples)'
run <<'CMD'
python3 fabric_calc.py coll allreduce --n 64 --size 14e9 --link-gbs 50 --alpha-us 5
python3 fabric_calc.py coll allreduce --n 64 --size 64e3 --link-gbs 50 --alpha-us 5
python3 fabric_calc.py wire --params 7e9 --dp 64 --nic-gbps 400
python3 fabric_calc.py step --params 7e9 --tokens-per-gpu 8192 --peak-tflops 989.5 --mfu 0.4 --dp 64 --nic-gbps 400
python3 fabric_calc.py mem --params 7.5e9 --dp 64
python3 fabric_calc.py train --params 405e9 --tokens 15.6e12 --gpus 16384 --peak-tflops 989.5 --mfu 0.4
python3 fabric_calc.py bubble --p 16 --m 64
CMD

echo '## part B: gloo on CPU over the Pod network: the sweep at two ranks and at four ranks'
echo '## step 4: the cluster must be a kind cluster that is already there'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx" ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
CL=${ctx#kind-}; NODE=$(kind get nodes --name "$CL" 2>/dev/null | head -n 1)
[ -n "$NODE" ] || { echo "no kind node found for cluster $CL" >&2; exit 2; }
HAVE=1
kubectl get ns "$NSR" "$NSB" "$NSF" >/dev/null 2>&1 && { echo "refusing to run: a p12-22 namespace from an earlier run is still there" >&2; HAVE=0; exit 2; }
run <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,CPU:.status.capacity.cpu,MEMORY:.status.capacity.memory
nproc
CMD

echo '## step 5: build the torch CPU image from 12.12'"'"'s hash-pinned recipe and load it into the cluster'
cp "$LABS/12-12-requirements.txt" gloo/requirements.txt
cp fabric_calc.py gloo/
cat >gloo/sweep.py <<'PY'
import datetime, os, resource, time
import torch, torch.distributed as dist
import fabric_calc as fc
rank, world = int(os.environ["RANK"]), int(os.environ["WORLD_SIZE"])
dist.init_process_group("gloo", timeout=datetime.timedelta(seconds=180))   # env:// set by torchrun
SIZES = [("1 KiB", 1 << 10, 20), ("16 KiB", 1 << 14, 20), ("256 KiB", 1 << 18, 20), ("4 MiB", 1 << 22, 10), ("16 MiB", 1 << 24, 5), ("64 MiB", 1 << 26, 5)]
pts, all_ok = [], True
for label, nbytes, iters in SIZES:                       # the sweep stops at 64 MiB, the size 12.12 measured
    x = torch.ones(nbytes // 4)                            # float32
    for _ in range(2): dist.all_reduce(x)                  # warm-up
    dist.barrier(); t0 = time.perf_counter()
    for _ in range(iters): dist.all_reduce(x)
    dt = (time.perf_counter() - t0) / iters
    all_ok = all_ok and bool((x == float(world) ** (2 + iters)).all())   # every element is world**reps
    pts.append((nbytes, dt))
    if rank == 0:
        print(f"size {label:>8}  time {dt * 1e3:9.3f} ms  algbw {nbytes / dt / 1e9:8.4f} GB/s  busbw {fc.busbw('allreduce', nbytes, dt, world) / 1e9:8.4f} GB/s", flush=True)
dist.barrier()
if rank == 0:
    print(f"ranks {world}, allreduce factor {fc.factor('allreduce', world):.2f}, sums correct: {all_ok}", flush=True)
    print("points " + " ".join(f"{s}:{t:.9f}" for s, t in pts), flush=True)
try: cg = int(open("/sys/fs/cgroup/memory.peak").read()) // 1048576
except OSError: cg = -1
print(f"rank {rank} peak RSS {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024} MiB, Pod cgroup peak {cg} MiB", flush=True)
dist.destroy_process_group()
PY
cat >gloo/rank.sh <<'SH'
#!/bin/sh
exec python -m torch.distributed.run --nnodes=2 --nproc-per-node="$PROCS" --node-rank="$JOB_COMPLETION_INDEX" --master-addr="$MASTER" --master-port=29500 /app/sweep.py
SH
cat >gloo/Dockerfile <<DOCKER
FROM $PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \\
 && python -c "import torch, torch.distributed as d; print('torch', torch.__version__, 'gloo', d.is_gloo_available())"
COPY fabric_calc.py sweep.py rank.sh /app/
ENV PYTHONPATH=/app
USER 65532:65532
DOCKER
run <<'CMD'
docker build --progress=plain -t "$GLOO" gloo 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
kind load docker-image "$GLOO" --name "$CL" 2>&1 | tail -n 1
CMD

echo '## step 6: three namespaces, each with its own ServiceAccount and a default-deny policy; the ranks may talk to each other'
cat >ns.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: p12-22-ranks
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-22-base
  labels: {pod-security.kubernetes.io/enforce: baseline, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-22-fabric
  labels: {pod-security.kubernetes.io/enforce: privileged, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
YAML
for n in $NSR $NSB $NSF; do cat >>ns.yaml <<YAML
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab, namespace: $n}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $n}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
YAML
done
cat >>ns.yaml <<YAML
---
apiVersion: v1
kind: Service
metadata: {name: ranks, namespace: $NSR}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: ranks}
  ports: [{name: rendezvous, port: 29500}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-ranks, namespace: $NSR}
spec:
  podSelector: {matchLabels: {app: ranks}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: ranks}}}]
  egress:
    - to: [{podSelector: {matchLabels: {app: ranks}}}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
YAML
run <<'CMD'
kubectl apply -f ns.yaml 2>&1 | grep -c created
kubectl get ns "$NSR" "$NSB" "$NSF" -L pod-security.kubernetes.io/enforce
CMD

rank_job() { # NAME PROCS_PER_POD MEM_LIMIT_MIB
cat <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: $1, namespace: $NSR}
spec:
  completionMode: Indexed
  completions: 2
  parallelism: 2
  backoffLimit: 0
  template:
    metadata:
      labels: {app: ranks}
    spec:
      subdomain: ranks
      restartPolicy: Never
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: ranks
          image: $GLOO
          imagePullPolicy: Never
          command: ["sh", "/app/rank.sh"]
          env:
            - {name: HOME, value: /tmp}
            - {name: TMPDIR, value: /tmp}
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: PROCS, value: "$2"}
            - {name: MASTER, value: "$1-0.ranks"}
            - {name: GLOO_SOCKET_IFNAME, value: eth0}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 500m, memory: 256Mi}, limits: {memory: ${3}Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
runjob() { # NAME PROCS MEM: apply and wait until the Job ends
  rank_job "$1" "$2" "$3" >"$1.yaml"; kubectl apply -f "$1.yaml" >/dev/null
  wait_until 420 eval "kubectl -n $NSR get job $1 -o jsonpath='{.status.conditions[*].type}' | grep -qE 'Complete|Failed'"
}
( while :; do docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.CPUPerc}}' "$NODE" >>mem.samples 2>/dev/null; sleep 4; done ) &
SAMPLER=$!

echo '## step 7: two ranks, two Pods, one process each: busbw equals algbw because the factor is 1'
runjob ranks-2 1 1024
run <<'CMD'
kubectl -n "$NSR" logs -l job-name=ranks-2 --tail=-1 --prefix=false | grep -E '^(size|ranks )'
kubectl -n "$NSR" logs -l job-name=ranks-2 --tail=-1 --prefix=false | grep -E '^rank ' | sort
CMD
check "the two-rank Job completed" test "$(kubectl -n $NSR get job ranks-2 -o jsonpath='{.status.succeeded}')" = 2
P1=$(kubectl -n "$NSR" logs -l job-name=ranks-2 --tail=-1 --prefix=false 2>/dev/null | sed -n 's/^rank 0 .*cgroup peak \([0-9]*\) MiB.*/\1/p' | head -n 1)
# The four-rank Pods run two processes each: the limit is twice the measured peak of one, plus a 50 percent margin, in 64 MiB steps.
LIM=$(python3 -c "import math; print(max(256, math.ceil(2 * float('${P1:-256}') * 1.5 / 64) * 64))")
echo "measured Pod peak with one process: ${P1:-unknown} MiB; the four-rank Pods get a limit of $LIM MiB (2 x peak x 1.5, rounded up to 64 MiB)"
echo

echo '## step 8: four ranks, two Pods, two processes each (torchrun --nproc-per-node=2): the factor is 1.5'
runjob ranks-4 2 "$LIM"
run <<'CMD'
kubectl -n "$NSR" logs -l job-name=ranks-4 --tail=-1 --prefix=false | grep -E '^(size|ranks )'
kubectl -n "$NSR" logs -l job-name=ranks-4 --tail=-1 --prefix=false | grep -E '^rank ' | sort
kubectl -n "$NSR" get pods -l job-name=ranks-4 -o custom-columns=NAME:.metadata.name,LIMIT:.spec.containers[0].resources.limits.memory,RESTARTS:.status.containerStatuses[0].restartCount,REASON:.status.containerStatuses[0].state.terminated.reason
CMD
check "the four-rank Job completed" test "$(kubectl -n $NSR get job ranks-4 -o jsonpath='{.status.succeeded}')" = 2
echo "the machine has $(nproc) CPUs for the node, the control plane and four ranks; the load average right after the run:"
cat /proc/loadavg
echo

echo '## step 9: the latency and bandwidth terms the measured points fit, from the same script'
for j in ranks-2 ranks-4; do
  n=$([ "$j" = ranks-2 ] && echo 2 || echo 4)
  kubectl -n "$NSR" logs -l "job-name=$j" --tail=-1 --prefix=false 2>/dev/null | sed -n 's/^points //p' | tr ' ' '\n' | tr ':' ' ' >"$j.pts"
  run <<CMD
echo "$j:"; python3 fabric_calc.py fit --n $n <$j.pts
CMD
done

echo '## part C: the Pod side of RDMA, by admission, with a fake extended resource'
echo '## step 10: advertise 8 of '"$RES"' on the node with a status patch (capacity and allocatable)'
run <<'CMD'
kubectl patch node "$NODE" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/rdma~1rdma_shared_device_a","value":"8"},{"op":"add","path":"/status/allocatable/rdma~1rdma_shared_device_a","value":"8"}]' >/dev/null
kubectl get node "$NODE" -o jsonpath='capacity {.status.capacity.rdma/rdma_shared_device_a}, allocatable {.status.allocatable.rdma/rdma_shared_device_a}{"\n"}'
CMD

hca_pod() { # NAME NAMESPACE RDMA(1|0) ADD_IPC_LOCK(1|0) HOSTNET(true|false)
  local caps='drop: ["ALL"]' lim='memory: 32Mi'
  [ "$4" = 1 ] && caps='drop: ["ALL"], add: ["IPC_LOCK"]'
  [ "$3" = 1 ] && lim="memory: 32Mi, $RES: 1"
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $2}
spec:
  hostNetwork: $5
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $BUSYBOX # busybox 1.36
      command: ["sh", "-c", "sleep 600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {$caps}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {$lim}}
YAML
}
hca_pod hca-only $NSR 1 0 false >hca-only.yaml
hca_pod hca-ipc $NSR 1 1 false >hca-ipc-restricted.yaml
hca_pod hca-ipc $NSB 1 1 false >hca-ipc-base.yaml
hca_pod hca-ipc $NSF 1 1 false >hca-ipc-fabric.yaml
hca_pod hostnet $NSB 0 0 true >hostnet-base.yaml
hca_pod hostnet $NSR 0 0 true >hostnet-restricted.yaml
hca_pod hostnet $NSF 0 0 true >hostnet-fabric.yaml

echo '## step 11: a Pod that only asks for the resource is admitted in the restricted namespace and the scheduler counts it'
run <<'CMD'
kubectl apply -f hca-only.yaml
kubectl -n "$NSR" wait --for=condition=Ready pod/hca-only --timeout=90s
kubectl describe node "$NODE" | grep -E '^ +rdma/rdma_shared_device_a'
CMD
check "the resource-only Pod runs in the restricted namespace" test "$(kubectl -n $NSR get pod hca-only -o jsonpath='{.status.phase}')" = Running

echo '## step 12 (deliberate): the same Pod with IPC_LOCK is refused in the restricted namespace and in the baseline namespace'
run <<'CMD'
kubectl apply -f hca-ipc-restricted.yaml
kubectl apply -f hca-ipc-base.yaml
CMD
check "IPC_LOCK is refused at restricted" bash -c "! kubectl -n $NSR get pod hca-ipc"
check "IPC_LOCK is refused at baseline" bash -c "! kubectl -n $NSB get pod hca-ipc"

echo '## step 13: in the privileged namespace the Pod is admitted; the audit and warn labels still say what it would break'
run <<'CMD'
kubectl apply -f hca-ipc-fabric.yaml
kubectl -n "$NSF" wait --for=condition=Ready pod/hca-ipc --timeout=90s
kubectl -n "$NSF" exec hca-ipc -- sh -c 'grep -E "^(CapBnd|CapEff|CapPrm)" /proc/self/status; grep -i "max locked memory" /proc/self/limits'
CMD
check "the IPC_LOCK Pod runs in the privileged namespace" test "$(kubectl -n $NSF get pod hca-ipc -o jsonpath='{.status.phase}')" = Running
BND=$(kubectl -n "$NSF" exec hca-ipc -- sh -c 'grep CapBnd /proc/self/status' 2>/dev/null | awk '{print $2}')
check "IPC_LOCK (bit 14) is in the bounding set and nothing else is" test "$(python3 -c "print(int('${BND:-0}',16))")" = 16384

echo '## step 14 (deliberate): a hostNetwork Pod is refused at baseline and at restricted, and admitted in the privileged namespace'
run <<'CMD'
kubectl apply -f hostnet-base.yaml
kubectl apply -f hostnet-restricted.yaml
kubectl apply -f hostnet-fabric.yaml
kubectl -n "$NSF" wait --for=condition=Ready pod/hostnet --timeout=90s
kubectl -n "$NSF" get pod hostnet -o jsonpath='podIP {.status.podIP}, hostIP {.status.hostIP}{"\n"}'
kubectl -n "$NSF" exec hostnet -- sh -c 'hostname; ip -o -4 addr show | cut -d" " -f2,7'
CMD
check "hostNetwork is refused at baseline" bash -c "! kubectl -n $NSB get pod hostnet"
check "a hostNetwork Pod shares the node address" test "$(kubectl -n $NSF get pod hostnet -o jsonpath='{.status.podIP}')" = "$(kubectl -n $NSF get pod hostnet -o jsonpath='{.status.hostIP}')"

echo '## step 15: the footprint: the node container at its peak while the ranks ran, then now, and host memory pressure'
kill "$SAMPLER" 2>/dev/null; SAMPLER=
cat >peak.py <<'PY'
import sys
peak, cpu = 0.0, 0.0
for line in open(sys.argv[1]):
    f = line.split()
    peak = max(peak, float(f[1][:-3]) * (1024 if f[1].endswith("GiB") else 1)); cpu = max(cpu, float(f[4].rstrip("%")))
print(f"peak of the node container while the ranks ran: {peak:.1f} MiB ({peak / 1024:.2f} GiB), CPU {cpu:.0f}% of {sys.argv[2]}00% ({sys.argv[2]} CPUs)")
PY
run <<'CMD'
python3 peak.py mem.samples "$(nproc)"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
CMD
echo '## step 16: clean up (the namespaces, the node patch, the image and the work directory go with the script)'
echo "checks failed: $FAILS"
exit $((FAILS > 0))
