# pg_demo.py STRATEGY BUNDLES WAIT HOLD: ask Ray for BUNDLES bundles of one CPU, wait WAIT seconds, report, hold HOLD seconds.
import sys, time, ray
from ray.util.placement_group import placement_group, placement_group_table, remove_placement_group
strategy, n, wait, hold = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
ray.init(address="auto", logging_level="ERROR")
t0 = time.time()
pg = placement_group([{"CPU": 1}] * n, strategy=strategy)
try:
    ray.get(pg.ready(), timeout=wait)
except Exception:
    pass
t = placement_group_table(pg)
nodes = len({v for v in t["bundles_to_node_id"].values() if v})
print(f"placement group {strategy}: {n} bundles of 1 CPU, state={t['state']}, bundles placed on {nodes} Ray node(s), after {time.time() - t0:.0f}s", flush=True)
time.sleep(hold)
remove_placement_group(pg)
