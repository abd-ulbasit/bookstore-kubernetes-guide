# Ray Train on two CPU workers: a torch model over gloo, a checkpoint per epoch on the volume at /ckpt.
import os, tempfile, time
import torch, torch.nn as nn
import ray.train
from ray.train import Checkpoint, CheckpointConfig, FailureConfig, RunConfig, ScalingConfig
from ray.train.torch import TorchTrainer, prepare_model

EPOCHS = 12

def train_loop(cfg):
    ctx = ray.train.get_context()
    rank = ctx.get_world_rank()
    torch.manual_seed(0)
    model = prepare_model(nn.Sequential(nn.Linear(32, 64), nn.ReLU(), nn.Linear(64, 1)))  # DistributedDataParallel over gloo
    opt = torch.optim.SGD(model.parameters(), lr=0.05)
    start, ckpt = 0, ray.train.get_checkpoint()
    if ckpt:
        with ckpt.as_directory() as d:
            st = torch.load(os.path.join(d, "state.pt"), weights_only=True)
        model.module.load_state_dict(st["model"])
        opt.load_state_dict(st["opt"])
        start = st["epoch"] + 1
    print(f"TRAIN rank={rank} world={ctx.get_world_size()} start_epoch={start} resumed={ckpt is not None}", flush=True)
    g = torch.Generator().manual_seed(rank)
    for epoch in range(start, EPOCHS):
        for _ in range(20):
            x = torch.randn(128, 32, generator=g)
            loss = nn.functional.mse_loss(model(x), x.sum(1, keepdim=True))
            opt.zero_grad(); loss.backward(); opt.step()
        time.sleep(5)  # stands in for a longer step, so there is time to kill a worker
        with tempfile.TemporaryDirectory() as d:
            metrics = {"epoch": epoch, "loss": loss.item()}
            if rank == 0:
                torch.save({"model": model.module.state_dict(), "opt": opt.state_dict(), "epoch": epoch}, os.path.join(d, "state.pt"))
                ray.train.report(metrics, checkpoint=Checkpoint.from_directory(d))
            else:
                ray.train.report(metrics)
        print(f"TRAIN rank={rank} epoch={epoch} loss={loss.item():.4f}", flush=True)

trainer = TorchTrainer(
    train_loop,
    scaling_config=ScalingConfig(num_workers=2, use_gpu=False, resources_per_worker={"CPU": 1}),
    run_config=RunConfig(name="p12-23", storage_path="/ckpt", failure_config=FailureConfig(max_failures=2),
                         checkpoint_config=CheckpointConfig(num_to_keep=2)),
)
result = trainer.fit()
print("TRAIN finished:", result.metrics, flush=True)
