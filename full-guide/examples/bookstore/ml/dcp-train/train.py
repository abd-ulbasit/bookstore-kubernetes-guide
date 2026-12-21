"""A small model sharded with FSDP2 over gloo and checkpointed with torch.distributed.checkpoint.

CPU stand-in: nothing here measures a GPU, NCCL or real storage. Run it under torchrun, which
sets RANK and WORLD_SIZE. The data depends only on the step and the rank, so a restart sees the
same stream; a checkpoint exists only once its directory has its final name and `latest` names it.
"""
import argparse, os, resource, shutil, signal, sys, time
from datetime import timedelta

import torch
import torch.distributed as dist
import torch.distributed.checkpoint as dcp
import torch.nn as nn
from torch.distributed.checkpoint.state_dict import get_state_dict, set_state_dict
from torch.distributed.checkpoint.stateful import Stateful
from torch.distributed.fsdp import fully_shard

ap = argparse.ArgumentParser()
ap.add_argument("--run-dir", required=True)
ap.add_argument("--steps", type=int, default=200)
ap.add_argument("--ckpt-every", type=int, default=20)
ap.add_argument("--mode", choices=["sync", "async"], default="sync")
ap.add_argument("--hidden", type=int, default=1024)
ap.add_argument("--throttle-mibs", type=float, default=0.0, help="write no faster than this, to stand in for a slow tier; 0 is off")
ap.add_argument("--step-sleep", type=float, default=0.0)
ap.add_argument("--pg-timeout", type=int, default=60, help="seconds before a stuck collective raises")
ap.add_argument("--sigterm-save", type=int, default=0, help="1: on SIGTERM every rank saves at the next step, then exits 143")
ap.add_argument("--keep", type=int, default=2)
ap.add_argument("--fail-backoff", type=float, default=0.0, help="seconds to wait after a failed collective before exiting (elastic runs)")
args = ap.parse_args()

rank, world = int(os.environ["RANK"]), int(os.environ["WORLD_SIZE"])
torch.set_num_threads(1)
dist.init_process_group("gloo", timeout=timedelta(seconds=args.pg_timeout))
ckpt_pg = dist.new_group(backend="gloo", timeout=timedelta(seconds=args.pg_timeout))  # the saver's own group, apart from training's
open("/tmp/worker.pid", "w").write(str(os.getpid()))


class Throttled(dcp.FileSystemWriter):
    """Finish a save no sooner than size / rate. Lab only: it stands in for a slow storage tier."""
    def __init__(self, path, mibs):
        super().__init__(path); self.mibs = mibs; self.t0 = time.monotonic()
    def finish(self, metadata, results):
        super().finish(metadata, results)
        if self.mibs > 0:
            size = sum(f.stat().st_size for f in os.scandir(self.path) if f.is_file())
            time.sleep(max(0.0, size / (self.mibs * 1048576) - (time.monotonic() - self.t0)))


class App(Stateful):
    def __init__(self, model, opt): self.model, self.opt, self.step, self.saved_world = model, opt, 0, 0
    def state_dict(self):
        m, o = get_state_dict(self.model, self.opt)
        return {"model": m, "optim": o, "step": self.step, "world": world}
    def load_state_dict(self, sd):
        set_state_dict(self.model, self.opt, model_state_dict=sd["model"], optim_state_dict=sd["optim"])
        self.step, self.saved_world = int(sd["step"]), int(sd["world"])


h = args.hidden
torch.manual_seed(0)  # the same initial weights on every rank; fully_shard then keeps one shard per rank
model = nn.Sequential(nn.Linear(512, h), nn.ReLU(), nn.Linear(h, h), nn.ReLU(), nn.Linear(h, 512))
fully_shard(model)
opt = torch.optim.AdamW(model.parameters(), lr=1e-3)
app = App(model, opt)
target_w = torch.randn(512, 512, generator=torch.Generator().manual_seed(1)) / 512 ** 0.5


def wsum():  # a checksum of the full weights; every rank must call it, because it all-gathers
    return sum(p.full_tensor().double().sum().item() for p in model.parameters())


def log(msg):
    if rank == 0:
        print(f"t={time.time():.3f} world={world} {msg}", flush=True)


def batch(step):
    g = torch.Generator().manual_seed(step * 1000 + rank)
    x = torch.randn(64, 512, generator=g)
    return x, x @ target_w


os.makedirs(args.run_dir, exist_ok=True)
p = os.path.join(args.run_dir, "latest")
src = os.path.join(args.run_dir, open(p).read().strip()) if os.path.exists(p) else None
if src:
    t0 = time.time()
    dcp.load({"app": app}, checkpoint_id=src, process_group=ckpt_pg)
    log(f"resumed step={app.step} saved_world={app.saved_world} from={os.path.basename(src)} load_s={time.time() - t0:.2f} wsum={wsum():.6f}")
else:
    log("start step=0 (no checkpoint)")

stop = {"flag": 0}
if args.sigterm_save:  # without a handler SIGTERM ends the process at once, as it does for any program
    signal.signal(signal.SIGTERM, lambda *_: stop.update(flag=1))
pending = {"fut": None, "name": None, "t0": 0.0}


def commit(name):
    if rank == 0:
        shutil.rmtree(os.path.join(args.run_dir, name), ignore_errors=True)  # a step saved twice (killed between the rename and `latest`)
        os.rename(os.path.join(args.run_dir, name + ".partial"), os.path.join(args.run_dir, name))
        tmp = os.path.join(args.run_dir, "latest.tmp"); open(tmp, "w").write(name); os.replace(tmp, os.path.join(args.run_dir, "latest"))
        old = sorted(d for d in os.listdir(args.run_dir) if d.startswith("step-") and not d.endswith(".partial"))[:-args.keep]
        for d in old: shutil.rmtree(os.path.join(args.run_dir, d), ignore_errors=True)


def finish_pending():
    if pending["fut"] is None: return
    pending["fut"].result(); dist.barrier(ckpt_pg); commit(pending["name"])
    log(f"ckpt-done {pending['name']} total_s={time.time() - pending['t0']:.2f}")
    pending["fut"] = None


def save(mode):
    finish_pending()
    name = f"step-{app.step:06d}"; path = os.path.join(args.run_dir, name + ".partial")
    if rank == 0: shutil.rmtree(path, ignore_errors=True)
    dist.barrier(ckpt_pg)
    w = wsum(); t0 = time.time()
    if mode == "async":
        pending.update(fut=dcp.async_save({"app": app}, checkpoint_id=path, storage_writer=Throttled(path, args.throttle_mibs), process_group=ckpt_pg), name=name, t0=t0)
        log(f"ckpt {name} mode=async blocked_s={time.time() - t0:.2f} wsum={w:.6f}")
    else:
        dcp.save({"app": app}, checkpoint_id=path, storage_writer=Throttled(path, args.throttle_mibs), process_group=ckpt_pg)
        dist.barrier(ckpt_pg); commit(name)
        log(f"ckpt {name} mode=sync blocked_s={time.time() - t0:.2f} wsum={w:.6f}")


lossf = nn.MSELoss()
try:
    while app.step < args.steps:
        t0 = time.time()
        x, y = batch(app.step)
        loss = lossf(model(x), y); opt.zero_grad(); loss.backward(); opt.step()
        app.step += 1
        if args.step_sleep: time.sleep(args.step_sleep)
        log(f"step={app.step} loss={loss.item():.4f} step_s={time.time() - t0:.3f}")
        if args.sigterm_save:
            flag = torch.tensor([stop["flag"]]); dist.all_reduce(flag, op=dist.ReduceOp.MAX)  # told to stop on any rank? every rank learns it here
            if flag.item():
                t1 = time.time(); save("sync"); log(f"saved-on-sigterm step={app.step} took_s={time.time() - t1:.2f}")
                sys.exit(143)
        if app.step % args.ckpt_every == 0: save(args.mode)
except RuntimeError as e:  # a peer died: gloo says so at once, long before the rendezvous drops the dead node
    print(f"rank={rank} collective failed: {str(e)[:120]}", flush=True)
    time.sleep(args.fail_backoff)  # outwait the rendezvous keep-alive window, or the next round still counts the dead node
    raise

finish_pending()
log(f"done step={app.step}")
print(f"rank={rank} peak_rss_mib={resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024}", flush=True)
dist.destroy_process_group()
