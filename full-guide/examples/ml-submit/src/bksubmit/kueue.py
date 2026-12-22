"""The API calls of submit and why, over the dynamic CustomObjectsApi.

Kueue and JobSet objects have no typed models in the client, so a list call returns a
dict. kube_ops.paginate (08.08) wants an object with .items, item.metadata.uid and
.metadata._continue, so `listed` wraps the dict in that shape and keeps the raw item.
Every call goes through kube_ops.call_with_retry, which waits out a 429.
"""
from types import SimpleNamespace

from kubernetes.client.exceptions import ApiException

import kube_ops

GROUP, VERSION = "kueue.x-k8s.io", "v1beta2"
JOBSET = ("jobset.x-k8s.io", "v1alpha2", "jobsets")


def listed(list_fn):
    """Make a custom-object list call look like a typed list, for kube_ops.paginate."""
    def call(*args, **kwargs):
        page = list_fn(*args, **kwargs)
        items = [SimpleNamespace(metadata=SimpleNamespace(uid=i["metadata"]["uid"]), raw=i)
                 for i in page.get("items", [])]
        token = (page.get("metadata") or {}).get("continue")
        return SimpleNamespace(items=items, metadata=SimpleNamespace(_continue=token))
    return call


class _Unreadable:
    """What cluster_queue returns when the API says 403: the queue may exist, this identity
    cannot read it. Falsy, so code that only wants the queue's data can test `if cq`."""

    def __bool__(self):
        return False

    def __repr__(self):
        return "UNREADABLE"


UNREADABLE = _Unreadable()


class Kueue:
    """The reads submit and why make. `co` is a CustomObjectsApi, or a fake with its methods."""

    def __init__(self, co, page_size=100, **retry):
        self.co, self.page_size, self.retry = co, page_size, retry
        self.list_calls = 0  # list requests made by the last _list, a retried page counted again

    def _list(self, fn, *args, **kwargs):
        calls = []

        def counted(*a, **kw):
            calls.append(1)
            return fn(*a, **kw)

        pages = kube_ops.paginate(listed(counted), *args, limit=self.page_size, **kwargs)
        items = [item.raw for item in pages]
        self.list_calls = len(calls)
        return items

    def _get(self, fn, *args):
        """One object, or None on a 404. Other errors (a 403 above all) are raised."""
        try:
            return kube_ops.call_with_retry(fn, *args, **self.retry)
        except ApiException as exc:
            if exc.status == 404:
                return None
            raise

    def local_queues(self, namespace):
        return self._list(self.co.list_namespaced_custom_object, GROUP, VERSION, namespace,
                          "localqueues")

    def cluster_queue(self, name):
        """The ClusterQueue, None if it does not exist (404), UNREADABLE if this identity may not
        read it (403). The tool then skips the quota check, as the queue is advisory input."""
        try:
            return self._get(self.co.get_cluster_custom_object, GROUP, VERSION, "clusterqueues",
                             name)
        except ApiException as exc:
            if exc.status == 403:
                return UNREADABLE
            raise

    def priority_class(self, name):
        return self._get(self.co.get_cluster_custom_object, GROUP, VERSION,
                         "workloadpriorityclasses", name)

    def jobset(self, namespace, name):
        g, v, p = JOBSET
        return self._get(self.co.get_namespaced_custom_object, g, v, namespace, p, name)

    def workloads(self, namespace, label_selector=None):
        kwargs = {"label_selector": label_selector} if label_selector else {}
        return self._list(self.co.list_namespaced_custom_object, GROUP, VERSION, namespace,
                          "workloads", **kwargs)

    def workload_of(self, jobset):
        """The Workload Kueue made for a JobSet, found by the job-uid label, or None."""
        sel = f"kueue.x-k8s.io/job-uid={jobset['metadata']['uid']}"
        found = self.workloads(jobset["metadata"]["namespace"], sel)
        return found[0] if found else None
