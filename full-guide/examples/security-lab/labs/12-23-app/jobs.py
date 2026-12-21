# jobs.py sleep SECONDS | quick: the two RayJob entrypoints. Both run one task on a worker.
import socket, sys, time, ray
ray.init()
@ray.remote(num_cpus=0.1)
def where():
    return socket.gethostname()
host = ray.get(where.remote())
print(f"JOB task ran on {host}", flush=True)
if sys.argv[1] == "sleep":
    for i in range(int(sys.argv[2]) // 10):
        print(f"JOB heartbeat {i}", flush=True)
        time.sleep(10)
else:
    time.sleep(5)
print("JOB done", flush=True)
