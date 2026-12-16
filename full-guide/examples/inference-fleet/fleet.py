#!/usr/bin/env python3
"""Fleet arithmetic for chapter 12.19. Standard library only. No defaults: every
number is an argument, so a figure typed from memory cannot slip in. The
tensor-parallel rule is serving_calc.py from examples/serving-calc (12.17),
which must sit next to this file; the lab copies both."""
import argparse, math

import serving_calc

GIB = 1024 ** 3


def gpus_per_replica(params, bytes_per_param, kv_bytes_per_token, attention_heads,
                     kv_heads, tokens_in_flight, gpu_gib, usable, limit=64):
    """The rule: the smallest tensor-parallel degree that serving_calc accepts for
    the model (it divides the attention heads, and it divides the KV heads or is
    a multiple of them) and keeps weights plus KV cache per GPU within usable x
    GPU memory. Degrees up to `limit` are tried. A degree above the KV heads
    replicates each KV head, so the per-GPU figure here is then optimistic for
    the cache (12.17)."""
    total = params * bytes_per_param + kv_bytes_per_token * tokens_in_flight
    for tp in serving_calc.tensor_parallel_choices(attention_heads, kv_heads, limit):
        if total / tp <= usable * gpu_gib * GIB:
            return tp, total / tp / GIB
    return None, None


def cache_tokens(params, bytes_per_param, kv_bytes_per_token, gpu_gib, usable, tp=1):
    return (usable * gpu_gib * GIB * tp - params * bytes_per_param) / kv_bytes_per_token


def read_sweep(path):
    with open(path) as f:
        rows = [l.split() for l in f.read().splitlines()[1:] if l.strip()]
    return sorted((int(r[0]), float(r[1]), float(r[2])) for r in rows)


def knee(rows):
    """12.13's rule: the smallest concurrency whose doubling adds under 10 percent."""
    thr = {c: t for c, t, _ in rows}
    for c, _, _ in rows:
        if 2 * c in thr and thr[2 * c] < 1.10 * thr[c]:
            return c
    return rows[-1][0]


def planning_point(rows, slo_s):
    """The best throughput at or below the knee whose TTFT p95 meets the SLO."""
    ok = [r for r in rows if r[0] <= knee(rows) and r[2] <= slo_s]
    return max(ok, key=lambda r: r[1]) if ok else None


def zone_plan(replicas, per_node, zones):
    """06.06's method: nodes = ceil(replicas / per node), N+1 adds a node, and a
    zone may fail when the other zones alone hold the nodes."""
    nodes = math.ceil(replicas / per_node)
    per_zone = math.ceil(nodes / (zones - 1))
    return nodes, nodes + 1, per_zone * zones


def region_plan(peak_replicas, regions):
    per_region = math.ceil(peak_replicas / (regions - 1))
    return per_region, per_region * regions, peak_replicas / (per_region * regions)


def usd_per_mtok(usd_per_gpu_hour, gpus, tok_s, factor):
    return usd_per_gpu_hour * gpus / (tok_s * factor * 3600) * 1e6


def reserve_plan(profile, gpus, on_demand, reserved):
    """profile: (hours, replicas) pairs for one day. A replica level is reserved
    when it runs for at least reserved/on_demand of the day."""
    peak = max(r for _, r in profile)
    hours_at = lambda k: sum(h for h, r in profile if r >= k)
    base = max([k for k in range(1, peak + 1) if hours_at(k) / 24 >= reserved / on_demand] or [0])
    used = sum(h * r for h, r in profile)
    od_only = used * gpus * on_demand
    all_res = peak * 24 * gpus * reserved
    mixed = base * 24 * gpus * reserved + (used - sum(h * min(r, base) for h, r in profile)) * gpus * on_demand
    return base, od_only, all_res, mixed


def spot_effective(spot, wasted_s, per_hour):
    return spot * (1 + per_hour * wasted_s / 3600)


def spot_break_even(on_demand, spot, wasted_s):
    return (on_demand / spot - 1) * 3600 / wasted_s


def api_break_even(gpu_usd_h, tok_s, in_tok, out_tok, api_in, api_out):
    """The utilisation at which one GPU costs what the API would for the same
    output tokens, input tokens included. Prices are per million tokens."""
    api_per_out_mtok = api_out + api_in * in_tok / out_tok
    gpu_per_mtok_full = gpu_usd_h / (tok_s * 3600) * 1e6
    return gpu_per_mtok_full / api_per_out_mtok


def kv_transfer(kv_bytes_per_token, gbit, efficiency):
    """Seconds per prompt token to move the KV cache over a link."""
    return kv_bytes_per_token / (gbit * 1e9 / 8 * efficiency)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    def add(name, *flags):
        s = sub.add_parser(name)
        for f in flags:
            s.add_argument("--" + f, required=True, type=(str if f in ("sweep", "profile") else float))
        return s
    add("gpus", "params", "bytes-per-param", "kv-bytes-per-token", "attention-heads", "kv-heads", "tokens-in-flight", "gpu-gib", "usable")
    add("plan", "sweep", "slo-ttft-s", "peak-rps")
    add("zones", "replicas", "gpus-per-replica", "gpus-per-node", "zones")
    add("regions", "peak-replicas", "regions", "ttft-s", "rtt-ms")
    add("cost", "usd-per-gpu-hour", "gpus", "tok-s", "slo-factor")
    add("reserve", "profile", "gpus-per-replica", "on-demand", "reserved")
    add("spot", "on-demand", "spot", "restart-s", "redo-s")
    add("api", "gpu-usd-per-hour", "tok-s", "in-tokens", "out-tokens", "api-in", "api-out")
    add("pd", "kv-bytes-per-token", "gbit", "efficiency", "prefill-tok-s")
    a = p.parse_args()
    v = {k: x for k, x in vars(a).items() if k != "cmd"}
    if a.cmd == "gpus":
        tp, per = gpus_per_replica(v["params"], v["bytes_per_param"], v["kv_bytes_per_token"], int(v["attention_heads"]), int(v["kv_heads"]),
                                   v["tokens_in_flight"], v["gpu_gib"], v["usable"])
        if tp is None:
            print("no valid tensor-parallel degree up to 64 fits")
        else:
            room = cache_tokens(v["params"], v["bytes_per_param"], v["kv_bytes_per_token"], v["gpu_gib"], v["usable"], tp)
            print(f"tensor-parallel {tp}: {per:.1f} GiB per GPU of {v['usable'] * v['gpu_gib']:.1f} usable; "
                  f"the cache has room for {room:,.0f} tokens against {v['tokens_in_flight']:,.0f} asked")
    elif a.cmd == "plan":
        rows = read_sweep(v["sweep"]); k = knee(rows); pt = planning_point(rows, v["slo_ttft_s"])
        if pt is None:
            print(f"knee at {k} users; no point at or below it meets TTFT p95 <= {v['slo_ttft_s']} s: refuse to plan")
        else:
            fac = pt[1] / max(t for _, t, _ in rows)
            print(f"knee at {k} users; planning point {pt[0]} users, {pt[1]:.3f} requests/s, TTFT p95 {pt[2]:.2f} s "
                  f"(SLO {v['slo_ttft_s']} s); SLO factor {fac:.2f}; replicas for {v['peak_rps']} requests/s: "
                  f"{math.ceil(v['peak_rps'] / pt[1])}")
    elif a.cmd == "zones":
        n = int(v["replicas"]); per_node = int(v["gpus_per_node"] // v["gpus_per_replica"])
        nodes, n1, zl = zone_plan(n, per_node, int(v["zones"]))
        print(f"{n} replicas, {per_node} per node: {nodes} nodes; N+1 {n1} nodes ({n1 * int(v['gpus_per_node'])} GPUs); "
              f"zone loss over {int(v['zones'])} zones {zl} nodes ({zl * int(v['gpus_per_node'])} GPUs)")
    elif a.cmd == "regions":
        per, total, normal = region_plan(int(v["peak_replicas"]), int(v["regions"]))
        print(f"{int(v['regions'])} regions: {per} replicas each, {total} in all for a peak of {int(v['peak_replicas'])}; "
              f"normal load {normal:.0%} of capacity; failed over, TTFT p95 {v['ttft_s']:.2f} s + {v['rtt_ms'] / 1000:.3f} s round trip "
              f"= {v['ttft_s'] + v['rtt_ms'] / 1000:.3f} s")
    elif a.cmd == "cost":
        c = usd_per_mtok(v["usd_per_gpu_hour"], v["gpus"], v["tok_s"], v["slo_factor"])
        print(f"{v['usd_per_gpu_hour']} USD x {v['gpus']:g} GPU, {v['tok_s']:,.2f} tok/s x SLO factor {v['slo_factor']:g}: {c:.4f} USD per million SLO-met tokens")
    elif a.cmd == "reserve":
        prof = [(float(h), int(r)) for h, r in (x.split(":") for x in v["profile"].split(","))]
        base, od, allres, mixed = reserve_plan(prof, v["gpus_per_replica"], v["on_demand"], v["reserved"])
        print(f"break-even {v['reserved'] / v['on_demand']:.1%} of the day; reserve {base} replicas; per day on-demand only "
              f"{od:,.0f}, all reserved for the peak {allres:,.0f}, reserved base + on-demand burst {mixed:,.0f} USD")
    elif a.cmd == "spot":
        wasted = v["restart_s"] + v["redo_s"]
        be = spot_break_even(v["on_demand"], v["spot"], wasted)
        print(f"restart {v['restart_s']:g} s + redo {v['redo_s']:g} s = {wasted:g} s lost per interruption; spot {v['spot']:.3f} "
              f"breaks even with on-demand {v['on_demand']:.3f} at {be:.1f} interruptions per hour; at 1 per hour spot costs "
              f"{spot_effective(v['spot'], wasted, 1):.3f} USD per GPU-hour")
    elif a.cmd == "api":
        u = api_break_even(v["gpu_usd_per_hour"], v["tok_s"], v["in_tokens"], v["out_tokens"], v["api_in"], v["api_out"])
        print(f"self-hosting breaks even with the API at {u:.1%} utilisation of one GPU")
    elif a.cmd == "pd":
        per_tok = kv_transfer(v["kv_bytes_per_token"], v["gbit"], v["efficiency"])
        share = per_tok * v["prefill_tok_s"]
        print(f"{v['gbit']:g} Gbit/s at {v['efficiency']:.0%}: {per_tok * 1e9:.0f} ns per prompt token; "
              f"{share:.0%} of a prefill running at {v['prefill_tok_s']:,.0f} tokens/s")


if __name__ == "__main__":
    main()
