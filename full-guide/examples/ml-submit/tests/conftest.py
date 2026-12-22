"""Fakes at the edge of the client. The commands run unchanged against a fake
CustomObjectsApi with the real method names, so no cluster is needed. The Kueue objects in
fixtures/ were recorded from a kind cluster by running labs/12-03-submit.sh."""
import json
from pathlib import Path

import pytest
from kubernetes.client.exceptions import ApiException

FIXTURES = Path(__file__).parent / "fixtures"
DIGEST = "busybox@sha256:" + "ab" * 32


def recorded(name):
    return json.loads((FIXTURES / f"{name}.json").read_text(encoding="utf-8"))


def api_error(status, headers=None, body=None):
    exc = ApiException(status=status, reason=f"status {status}", body=body)
    exc.headers = headers
    return exc


def doc(**over):
    """A valid spec document, as yaml.safe_load would give it."""
    base = {"name": "tune-1", "image": DIGEST, "command": ["sh", "-c", "true"], "workers": 2,
            "cpu": "250m", "memory": "64Mi", "priority": "research-low", "checkpoint": "ckpt"}
    base.update(over)
    return base


def cluster_queue(nominal="1", borrowing="500m", cohort="pool"):
    res = {"name": "cpu", "nominalQuota": nominal}
    if borrowing is not None:
        res["borrowingLimit"] = borrowing
    mem = {"name": "memory", "nominalQuota": "1Gi"}
    spec = {"resourceGroups": [{
        "coveredResources": ["cpu", "memory"], "flavors": [{"name": "f", "resources": [res, mem]}]}]}
    if cohort:
        spec["cohortName"] = cohort
    return {"metadata": {"name": "team-cq"}, "spec": spec}


class FakeCO:
    """The CustomObjectsApi calls submit and why make, over a few dicts. Lists page by `limit`
    with real continue tokens; patch keeps what it was given and returns None on a create,
    as client 37.0.3 does for a 201."""

    def __init__(self, namespace="team", queues=("research",), jobsets=(), workloads=(), cq=None,
                 priority_classes=("research-low",), patch_errors=()):
        self.namespace, self.jobsets = namespace, {j["metadata"]["name"]: j for j in jobsets}
        self.workloads, self.cq = list(workloads), cq or cluster_queue()
        self.queues = [{"metadata": {"name": q, "uid": f"lq-{q}"}, "spec": {"clusterQueue": "team-cq"}}
                       for q in queues]
        self.classes = {p: {"metadata": {"name": p}, "value": 100} for p in priority_classes}
        self.patch_errors, self.patches, self.list_calls = list(patch_errors), [], []

    def _page(self, items, limit, token):
        start = int(token or 0)
        end = start + (limit or len(items))
        return {"items": items[start:end],
                "metadata": {"continue": str(end) if end < len(items) else None}}

    def list_namespaced_custom_object(self, group, version, namespace, plural, limit=None,
                                      _continue=None, label_selector=None, **kw):
        self.list_calls.append((plural, limit, _continue, label_selector))
        if plural == "localqueues":
            items = self.queues
        else:
            items = self.workloads
            if label_selector:
                uid = label_selector.split("=", 1)[1]
                items = [w for w in items if w["metadata"]["labels"].get("kueue.x-k8s.io/job-uid") == uid]
        return self._page(items, limit, _continue)

    def get_cluster_custom_object(self, group, version, plural, name, **kw):
        if plural == "clusterqueues":
            return self.cq
        if name not in self.classes:
            raise api_error(404)
        return self.classes[name]

    def get_namespaced_custom_object(self, group, version, namespace, plural, name, **kw):
        if name not in self.jobsets:
            raise api_error(404)
        return self.jobsets[name]

    def patch_namespaced_custom_object(self, group, version, namespace, plural, name, body, **kw):
        if self.patch_errors:
            raise self.patch_errors.pop(0)
        self.patches.append((name, body, kw))
        existing = self.jobsets.get(name)
        if kw.get("dry_run"):
            return body
        rv = "1" if existing is None else existing["metadata"]["resourceVersion"]
        self.jobsets[name] = {**body, "metadata": {**body["metadata"], "resourceVersion": rv,
                                                   "uid": f"js-{name}"}}
        return None if existing is None else self.jobsets[name]


@pytest.fixture
def co():
    return FakeCO()
