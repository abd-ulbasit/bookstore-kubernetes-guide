import os
from ray import serve

@serve.deployment(num_replicas=1, ray_actor_options={"num_cpus": 0.1})
class Hello:
    def __call__(self, request):
        return os.environ.get("APP_VERSION", "v1")

app = Hello.bind()
