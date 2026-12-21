#!/usr/bin/env python3
"""Checkpoint arithmetic for chapter 12.21: size, write time, interval, restart cost, goodput, spares.

Standard library only, Python 3.9 or newer. Formulas, not measurements: they
need a failure rate and a write cost that you measure on your own fleet.

    python3 -I checkpoint_calc.py size --params 70e9
    python3 -I checkpoint_calc.py write --size-gb 980 --mibs 2000 --writers 1
    python3 -I checkpoint_calc.py interval --write-s 60 --mtbf-h 10 --restart-s 300
    python3 -I checkpoint_calc.py goodput --write-s 60 --mtbf-h 10 --restart-s 300
    python3 -I checkpoint_calc.py spares --nodes 64 --rate-per-node-day 0.003 --repair-h 48
    python3 -I checkpoint_calc.py llama3
"""
import argparse
import math
import sys

# Bytes per parameter. Source: the ZeRO paper (arXiv 1910.02054, section 3.1): mixed-precision
# Adam holds an fp16 copy of the parameters (2) and of the gradients (2), plus K = 12 bytes of
# optimizer state (an fp32 copy of the parameters, the momentum and the variance, 4 each):
# 2 + 2 + K = 16 bytes per parameter in memory. A checkpoint leaves the gradients out.
ZERO_FP16_PARAMS, ZERO_FP16_GRADS, ZERO_K = 2, 2, 12
BYTES_PER_PARAM = {
    "training-state": ZERO_FP16_PARAMS + ZERO_FP16_GRADS + ZERO_K,   # 16: what the GPUs hold
    "mixed-adam": ZERO_FP16_PARAMS + ZERO_K,                         # 14: fp16 weights + optimizer state
    "optimizer-only": ZERO_K,                                        # 12: the fp32 state rebuilds the fp16 copy
    "weights-bf16": 2,                                               # 2: weights alone, no resume of Adam
}

# Llama 3 paper (arXiv 2407.21783, section 3.3.4): the 54-day snapshot of Llama 3 405B pre-training.
LLAMA3 = dict(days=54, interruptions=466, planned=47, unexpected=419, hardware_share=0.78,
              gpu_share=0.587, gpus=16384, gpus_per_server=8, effective_training=0.90)

MIB, GIB = 1024 ** 2, 1024 ** 3


def ckpt_bytes(params, kind="mixed-adam"):
    return params * BYTES_PER_PARAM[kind]


def write_seconds(size_bytes, mibs_per_writer, writers=1):
    """Seconds to write size_bytes when `writers` ranks each write at mibs_per_writer MiB/s."""
    if mibs_per_writer <= 0 or writers < 1:
        raise ValueError("bandwidth and writers must be positive")
    return size_bytes / (mibs_per_writer * MIB * writers)


def young_interval(write_s, mtbf_s):
    """Young (1974): compute time between checkpoints, sqrt(2 C M)."""
    return math.sqrt(2.0 * write_s * mtbf_s)


def daly_interval(write_s, mtbf_s, restart_s=0.0):
    """The form Daly (2006) is quoted as, sqrt(2 C (M + R)): Young's with the restart time added to M."""
    return math.sqrt(2.0 * write_s * (mtbf_s + restart_s))


def lost_per_failure(restart_s, interval_s):
    """Expected seconds lost to one failure: restart cost plus, on average, half an interval of recompute."""
    return restart_s + interval_s / 2.0


def waste_fraction(write_s, interval_s, mtbf_s, restart_s):
    """First-order share of wall time that is not useful training: C/tau + (R + tau/2)/M."""
    return write_s / interval_s + lost_per_failure(restart_s, interval_s) / mtbf_s


def goodput(write_s, interval_s, mtbf_s, restart_s):
    """Training goodput: useful training time over wall-clock time, first order, never below zero."""
    return max(0.0, 1.0 - waste_fraction(write_s, interval_s, mtbf_s, restart_s))


def measured_goodput(useful_steps, step_s, wall_s):
    """The same ratio from a run: steps that count, times the step time, over the wall clock."""
    return useful_steps * step_s / wall_s


def fleet_mtbf_s(node_mtbf_s, nodes):
    """Mean time between failures of n nodes, if they fail independently at a constant rate."""
    return node_mtbf_s / nodes


def poisson_cdf(k, mu):
    return sum(math.exp(-mu) * mu ** i / math.factorial(i) for i in range(k + 1))


def spares_needed(nodes, rate_per_node_day, repair_h, risk=0.01):
    """Smallest spare pool s with P(more than s nodes down at once) <= risk.

    Nodes down at once is modelled as Poisson with mean nodes * rate * repair time."""
    mu = nodes * rate_per_node_day * repair_h / 24.0
    s = 0
    while 1.0 - poisson_cdf(s, mu) > risk:
        s += 1
    return s, mu


def llama3_rates():
    d = LLAMA3
    hw = d["unexpected"] * d["hardware_share"]
    servers = d["gpus"] // d["gpus_per_server"]
    return dict(per_day=d["unexpected"] / d["days"], mtbi_h=d["days"] * 24 / d["unexpected"], hardware=hw,
                servers=servers, hw_per_server_day=hw / d["days"] / servers, ok=d["planned"] + d["unexpected"] == d["interruptions"])


def fmt_bytes(b):
    return f"{b / 1e9:,.1f} GB ({b / GIB:,.1f} GiB)"


def fmt_s(s):
    return f"{s:,.0f} s ({s / 60:,.1f} min)" if s >= 120 else f"{s:,.1f} s"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("size"); p.add_argument("--params", type=float, required=True)
    p = sub.add_parser("write"); p.add_argument("--size-gb", type=float, required=True); p.add_argument("--mibs", type=float, required=True); p.add_argument("--writers", type=int, default=1)
    for name in ("interval", "goodput"):
        p = sub.add_parser(name)
        p.add_argument("--write-s", type=float, required=True); p.add_argument("--mtbf-h", type=float, required=True)
        p.add_argument("--restart-s", type=float, default=0.0)
        if name == "goodput": p.add_argument("--interval-s", type=float)
    p = sub.add_parser("spares"); p.add_argument("--nodes", type=int, required=True); p.add_argument("--rate-per-node-day", type=float, required=True)
    p.add_argument("--repair-h", type=float, required=True); p.add_argument("--risk", type=float, default=0.01)
    sub.add_parser("llama3")
    a = ap.parse_args(argv)

    if a.cmd == "size":
        print(f"{a.params:.3g} parameters")
        for k, b in BYTES_PER_PARAM.items():
            print(f"  {k:15s} {b:2d} bytes/param  {fmt_bytes(a.params * b)}")
    elif a.cmd == "write":
        t = write_seconds(a.size_gb * 1e9, a.mibs, a.writers)
        print(f"{a.size_gb:g} GB at {a.mibs:g} MiB/s x {a.writers} writer(s): {fmt_s(t)}")
    elif a.cmd == "interval":
        m = a.mtbf_h * 3600
        print(f"Young  sqrt(2 C M)        = {fmt_s(young_interval(a.write_s, m))}")
        print(f"Daly   sqrt(2 C (M + R))  = {fmt_s(daly_interval(a.write_s, m, a.restart_s))}")
    elif a.cmd == "goodput":
        m = a.mtbf_h * 3600
        tau = a.interval_s or young_interval(a.write_s, m)
        print(f"interval {fmt_s(tau)}: checkpoint cost {a.write_s / tau:.1%}, failures {lost_per_failure(a.restart_s, tau) / m:.1%}, "
              f"training goodput {goodput(a.write_s, tau, m, a.restart_s):.1%}")
    elif a.cmd == "spares":
        s, mu = spares_needed(a.nodes, a.rate_per_node_day, a.repair_h, a.risk)
        print(f"{a.nodes} nodes, mean {mu:.3f} nodes down at once: {s} spare(s) keep P(more than {s} down) <= {a.risk:.0%}")
    elif a.cmd == "llama3":
        r = llama3_rates()
        print(f"{LLAMA3['interruptions']} = {LLAMA3['planned']} planned + {LLAMA3['unexpected']} unexpected: {r['ok']}")
        print(f"unexpected: {r['per_day']:.2f} per day, one every {r['mtbi_h']:.2f} h")
        print(f"hardware-attributed (78%): {r['hardware']:.0f}; per server per day ({r['servers']} servers): {r['hw_per_server_day']:.5f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
