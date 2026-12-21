# actor_demo.py create|look: a detached actor that counts, to see whether cluster state survives a head restart.
import sys, ray
ray.init(address="auto", namespace="p12", logging_level="ERROR")
print("alive Ray nodes:", sum(1 for n in ray.nodes() if n["Alive"]))
if sys.argv[1] == "create":
    @ray.remote(num_cpus=0.1)
    class Counter:
        def __init__(self): self.n = 0
        def incr(self):
            self.n += 1
            return self.n
    c = Counter.options(name="counter", lifetime="detached").remote()
    print("counter created, counts:", [ray.get(c.incr.remote()) for _ in range(3)])
else:
    try:
        c = ray.get_actor("counter")
        print("counter still there, next count:", ray.get(c.incr.remote()))
    except ValueError as e:
        print("counter is gone:", str(e).splitlines()[0])
