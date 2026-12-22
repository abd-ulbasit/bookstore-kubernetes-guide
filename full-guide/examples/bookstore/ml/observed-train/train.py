"""A data-parallel loop over gloo that exports its own per-rank metrics (chapter 12.24).

CPU stand-in: nothing here measures a GPU, NCCL or real storage. Run it under any launcher that sets
RANK, WORLD_SIZE, MASTER_ADDR and MASTER_PORT. Every step is timed in three phases: `data` (making
the batch), `compute` (forward, backward and the optimiser) and `communicate` (the gradient
all-reduce). A thread serves them in the Prometheus text format on --port. A rank stopped with
SIGSTOP stops its metrics thread too, so its scrape fails; that is the harsh case, where the whole
process freezes. In a hang inside a collective or on a stalled loader the process and its metrics
thread stay alive: the scrape succeeds and every rank's counters stay flat.
Rank 0 writes a checkpoint to --ckpt-dir every --ckpt-interval-s seconds. The file --control, if it
exists, is read as JSON on every step: {"data_delay_s": 0.3} makes every rank's data phase that slow,
which stands in for a starved input pipeline.
"""
import argparse, json, os, sys, threading, time
from datetime import timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import torch
import torch.distributed as dist
import torch.nn as nn

ap = argparse.ArgumentParser()
ap.add_argument("--steps", type=int, default=1_000_000)
ap.add_argument("--batch", type=int, default=512)
ap.add_argument("--hidden", type=int, default=1024)
ap.add_argument("--port", type=int, default=9100)
ap.add_argument("--pg-timeout", type=int, default=120, help="seconds before a stuck collective raises")
ap.add_argument("--ckpt-dir", default="/ckpt")
ap.add_argument("--ckpt-interval-s", type=float, default=20.0)
ap.add_argument("--control", default="/ckpt/control.json")
ap.add_argument("--ref-step-s", type=float, default=0.0, help="the step time of a healthy job, for the goodput ratio; 0 takes the median of steps 20 to 119")
args = ap.parse_args()

rank, world = int(os.environ["RANK"]), int(os.environ["WORLD_SIZE"])
torch.set_num_threads(1)
dist.init_process_group("gloo", timeout=timedelta(seconds=args.pg_timeout))
open("/tmp/worker.pid", "w").write(str(os.getpid()))

h = args.hidden
torch.manual_seed(0)  # the same initial weights on every rank, as data parallelism needs
model = nn.Sequential(nn.Linear(512, h), nn.ReLU(), nn.Linear(h, h), nn.ReLU(), nn.Linear(h, 512))
params = list(model.parameters())
nparams = sum(p.numel() for p in params)
opt = torch.optim.SGD(params, lr=1e-3, momentum=0.9)
target_w = torch.randn(512, 512, generator=torch.Generator().manual_seed(1)) / 512 ** 0.5
lossf = nn.MSELoss()

# The stand-in's peak: the best of five 1024 x 1024 float32 matrix products on one thread, in FLOP/s.
# A real MFU divides by the datasheet peak of the GPU (chapter 12.22); a CPU has none to quote.
a = torch.randn(1024, 1024)
best = 0.0
for _ in range(5):
    t = time.perf_counter(); a @ a; best = max(best, 2 * 1024 ** 3 / (time.perf_counter() - t))
FLOPS_PER_SAMPLE = 6 * nparams  # forward and backward, 6 x parameters, as chapter 12.22 counts

BUCKETS = [0.05, 0.075, 0.1, 0.15, 0.2, 0.3, 0.5, 0.75, 1, 2, 5, 10, 30]
M = {"steps": 0, "samples": 0, "sum": 0.0, "bucket": [0] * (len(BUCKETS) + 1),
     "phase": {"data": 0.0, "compute": 0.0, "communicate": 0.0}, "ckpt_ts": 0.0, "ckpt_s": 0.0, "step": 0, "ref": args.ref_step_s or None}
EARLY = []  # step times of steps 20 to 119, for the reference when none was given


def exposition():
    r, out = f'rank="{rank}"', []
    def put(name, kind, help_, lines):
        out.append(f"# HELP {name} {help_}\n# TYPE {name} {kind}")
        out.extend(f"{name}{s} {v}" for s, v in lines)
    cum, hist = 0, []
    for le, n in zip(BUCKETS + ["+Inf"], M["bucket"]):
        cum += n; hist.append((f'_bucket{{{r},le="{le}"}}', cum))
    out.append("# HELP train_step_seconds Wall time of one training step.\n# TYPE train_step_seconds histogram")
    out.extend(f"train_step_seconds{s} {v}" for s, v in hist)
    out.append(f"train_step_seconds_sum{{{r}}} {M['sum']:.6f}\ntrain_step_seconds_count{{{r}}} {M['steps']}")
    put("train_steps_total", "counter", "Steps this process has finished.", [(f"{{{r}}}", M["steps"])])
    put("train_step", "gauge", "The training step this process is on.", [(f"{{{r}}}", M["step"])])
    put("train_samples_total", "counter", "Samples this process has trained on.", [(f"{{{r}}}", M["samples"])])
    put("train_phase_seconds_total", "counter", "Seconds spent in each phase of the step.",
        [(f'{{{r},phase="{p}"}}', f"{v:.6f}") for p, v in M["phase"].items()])
    put("train_world_size", "gauge", "Ranks this job was started with.", [(f"{{{r}}}", world)])
    put("train_flops_per_sample", "gauge", "Model FLOPs per sample, 6 x parameters.", [(f"{{{r}}}", FLOPS_PER_SAMPLE)])
    put("train_peak_flops_per_second", "gauge", "Stand-in peak of this rank, measured at start.", [(f"{{{r}}}", f"{best:.0f}")])
    if M["ref"]:
        put("train_reference_step_seconds", "gauge", "Step time of a healthy job, for the goodput ratio.", [(f"{{{r}}}", f"{M['ref']:.4f}")])
    put("train_checkpoint_interval_seconds", "gauge", "Seconds between checkpoints.", [(f"{{{r}}}", args.ckpt_interval_s)])
    if rank == 0:  # only rank 0 writes checkpoints, so only rank 0 has the series
        put("train_checkpoint_last_success_timestamp_seconds", "gauge", "Unix time of the last finished checkpoint.", [(f"{{{r}}}", f"{M['ckpt_ts']:.3f}")])
        put("train_checkpoint_seconds", "gauge", "Seconds the last checkpoint took.", [(f"{{{r}}}", f"{M['ckpt_s']:.3f}")])
    return "\n".join(out) + "\n"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics": return self.send_error(404)
        body = exposition().encode()
        self.send_response(200); self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass


threading.Thread(target=ThreadingHTTPServer(("", args.port), Handler).serve_forever, daemon=True).start()


def data_delay():
    try: return float(json.load(open(args.control)).get("data_delay_s", 0))
    except (OSError, ValueError): return 0.0


def checkpoint(step):
    t = time.time()
    tmp = os.path.join(args.ckpt_dir, "latest.pt.tmp")
    torch.save({"step": step, "model": model.state_dict(), "optim": opt.state_dict()}, tmp)
    os.replace(tmp, os.path.join(args.ckpt_dir, "latest.pt"))  # a checkpoint exists only under its final name
    M["ckpt_s"], M["ckpt_ts"] = time.time() - t, time.time()


def log(msg):
    print(f"t={time.time():.3f} rank={rank} {msg}", flush=True)


if rank == 0:
    os.makedirs(args.ckpt_dir, exist_ok=True)
    checkpoint(0)
    log(f"start world={world} params={nparams} peak_gflops={best / 1e9:.1f}")
last_ckpt = time.time()
try:
    while M["step"] < args.steps:
        t0 = time.perf_counter()
        g = torch.Generator().manual_seed(M["step"] * 1000 + rank)
        x = torch.randn(args.batch, 512, generator=g); y = x @ target_w
        d = data_delay()
        if d: time.sleep(d)
        t1 = time.perf_counter()
        loss = lossf(model(x), y); opt.zero_grad(); loss.backward()
        t2 = time.perf_counter()
        flat = torch.cat([p.grad.flatten() for p in params])
        dist.all_reduce(flat); flat /= world
        i = 0
        for p in params:
            p.grad.copy_(flat[i:i + p.numel()].view_as(p)); i += p.numel()
        t3 = time.perf_counter()
        opt.step()
        t4 = time.perf_counter()
        step_s = t4 - t0
        M["phase"]["data"] += t1 - t0; M["phase"]["compute"] += (t2 - t1) + (t4 - t3); M["phase"]["communicate"] += t3 - t2
        M["steps"] += 1; M["step"] += 1; M["samples"] += args.batch; M["sum"] += step_s
        M["bucket"][next((j for j, b in enumerate(BUCKETS) if step_s <= b), len(BUCKETS))] += 1
        if 20 <= M["step"] < 120 and not args.ref_step_s: EARLY.append(step_s)
        if M["step"] == 120 and EARLY: M["ref"] = sorted(EARLY)[len(EARLY) // 2]
        if M["step"] % 50 == 0: log(f"step={M['step']} loss={loss.item():.4f} step_s={step_s:.3f}")
        if rank == 0 and time.time() - last_ckpt >= args.ckpt_interval_s:
            checkpoint(M["step"]); last_ckpt = time.time()
except RuntimeError as e:  # a peer stopped answering: gloo raises once --pg-timeout has passed
    log(f"collective failed at step={M['step']}: {str(e)[:160]}")
    sys.exit(1)
log(f"done step={M['step']}")
dist.destroy_process_group()
