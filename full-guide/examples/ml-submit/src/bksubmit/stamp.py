"""Stamp a JobSet from a Spec. Pure: no API calls, so a test compares the whole body."""
GROUP, VERSION, PLURAL = "jobset.x-k8s.io", "v1alpha2", "jobsets"
QUEUE_LABEL = "kueue.x-k8s.io/queue-name"
PRIORITY_LABEL = "kueue.x-k8s.io/priority-class"
SERVICE_ACCOUNT = "trainer"
UID = 65532  # the numeric user the guide's own images declare
CKPT_MOUNT = "/ckpt"


def stamp_jobset(spec, namespace, queue):
    """The JobSet for `spec` in `namespace`, queued on LocalQueue `queue`.

    Everything a researcher should not have to remember is fixed here: the queue and
    priority labels, the section 1 baseline, a ServiceAccount with no token, requests
    equal to what the quota check counted, and the checkpoint volume when one is named.
    """
    labels = {"app.kubernetes.io/name": spec.name, "app.kubernetes.io/managed-by": "bksubmit"}
    env = [
        {"name": "WORLD_SIZE", "value": str(spec.workers)},
        {"name": "RANK", "valueFrom": {"fieldRef": {
            "fieldPath": "metadata.annotations['batch.kubernetes.io/job-completion-index']"}}},
    ]
    mounts = [{"name": "tmp", "mountPath": "/tmp"}]
    volumes = [{"name": "tmp", "emptyDir": {}}]
    if spec.checkpoint:
        env.append({"name": "CKPT_DIR", "value": f"{CKPT_MOUNT}/{spec.name}"})
        mounts.append({"name": "ckpt", "mountPath": CKPT_MOUNT})
        volumes.append({"name": "ckpt", "persistentVolumeClaim": {"claimName": spec.checkpoint}})
    container = {
        "name": "worker",
        "image": spec.image,
        "command": spec.command,
        "env": env,
        "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                            "capabilities": {"drop": ["ALL"]}},
        "resources": {"requests": {"cpu": spec.cpu, "memory": spec.memory},
                      "limits": {"memory": spec.memory}},
        "volumeMounts": mounts,
    }
    pod = {
        "restartPolicy": "Never",
        "serviceAccountName": SERVICE_ACCOUNT,
        "automountServiceAccountToken": False,
        "securityContext": {"runAsNonRoot": True, "runAsUser": UID, "runAsGroup": UID,
                            "fsGroup": UID, "seccompProfile": {"type": "RuntimeDefault"}},
        "containers": [container],
        "volumes": volumes,
    }
    return {
        "apiVersion": f"{GROUP}/{VERSION}",
        "kind": "JobSet",
        "metadata": {
            "name": spec.name,
            "namespace": namespace,
            "labels": {**labels, QUEUE_LABEL: queue, PRIORITY_LABEL: spec.priority},
        },
        "spec": {
            "failurePolicy": {"maxRestarts": spec.max_restarts},
            "replicatedJobs": [{
                "name": "worker",
                "replicas": 1,
                "template": {"spec": {
                    "parallelism": spec.workers,
                    "completions": spec.workers,
                    "completionMode": "Indexed",
                    "backoffLimit": 0,
                    "template": {"metadata": {"labels": labels}, "spec": pod},
                }},
            }],
        },
    }
