from bksubmit import spec, stamp
from conftest import DIGEST, doc


def make(**over):
    return stamp.stamp_jobset(spec.parse(doc(**over)), "team", "research")


def pod(body):
    return body["spec"]["replicatedJobs"][0]["template"]["spec"]["template"]["spec"]


def test_the_queue_and_priority_labels_are_set():
    labels = make()["metadata"]["labels"]
    assert labels["kueue.x-k8s.io/queue-name"] == "research"
    assert labels["kueue.x-k8s.io/priority-class"] == "research-low"
    assert labels["app.kubernetes.io/managed-by"] == "bksubmit"


def test_every_pod_carries_the_section_1_baseline():
    p = pod(make())
    assert p["automountServiceAccountToken"] is False
    assert p["serviceAccountName"] == "trainer"
    assert p["securityContext"] == {"runAsNonRoot": True, "runAsUser": 65532, "runAsGroup": 65532,
                                    "fsGroup": 65532, "seccompProfile": {"type": "RuntimeDefault"}}
    c = p["containers"][0]
    assert c["securityContext"] == {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                                    "capabilities": {"drop": ["ALL"]}}
    assert c["image"] == DIGEST
    assert {"name": "tmp", "emptyDir": {}} in p["volumes"]


def test_requests_are_the_specs_and_memory_has_a_limit_and_cpu_has_none():
    c = pod(make(cpu="500m", memory="128Mi"))["containers"][0]
    assert c["resources"] == {"requests": {"cpu": "500m", "memory": "128Mi"},
                              "limits": {"memory": "128Mi"}}


def test_the_gang_is_one_indexed_job_of_n_workers():
    job = make(workers=4)["spec"]["replicatedJobs"][0]["template"]["spec"]
    assert (job["parallelism"], job["completions"], job["completionMode"]) == (4, 4, "Indexed")
    assert job["backoffLimit"] == 0


def test_the_checkpoint_claim_is_mounted_and_named_in_the_environment():
    p = pod(make(checkpoint="ckpt"))
    c = p["containers"][0]
    assert {"name": "ckpt", "persistentVolumeClaim": {"claimName": "ckpt"}} in p["volumes"]
    assert {"name": "ckpt", "mountPath": "/ckpt"} in c["volumeMounts"]
    assert {"name": "CKPT_DIR", "value": "/ckpt/tune-1"} in c["env"]


def test_without_a_checkpoint_there_is_no_volume_and_no_variable():
    d = doc()
    del d["checkpoint"]
    p = pod(stamp.stamp_jobset(spec.parse(d), "team", "research"))
    assert [v["name"] for v in p["volumes"]] == ["tmp"]
    assert all(e["name"] != "CKPT_DIR" for e in p["containers"][0]["env"])


def test_the_rank_comes_from_the_completion_index_annotation():
    env = {e["name"]: e for e in pod(make(workers=3))["containers"][0]["env"]}
    path = env["RANK"]["valueFrom"]["fieldRef"]["fieldPath"]
    assert path == "metadata.annotations['batch.kubernetes.io/job-completion-index']"
    assert env["WORLD_SIZE"]["value"] == "3"


def test_the_body_is_deterministic_so_a_second_apply_changes_nothing():
    assert make() == make()
