"""Fakes for the Kubernetes client. The tests replace the client at its edge:
a fake API object with the same method names, returning the same shapes, so
the code under test runs unchanged and no cluster is needed."""
import datetime as dt
import sys
from pathlib import Path
from types import SimpleNamespace as NS

import pytest
from kubernetes.client.exceptions import ApiException

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

NOW = dt.datetime(2026, 12, 21, 12, 0, tzinfo=dt.timezone.utc)


def api_error(status, headers=None, body=None):
    exc = ApiException(status=status, reason=f"status {status}", body=body)
    exc.headers = headers
    return exc


def page(items, token=None):
    return NS(items=items, metadata=NS(_continue=token))


def job(name, namespace="a", uid=None, done_ago=None, labels=None):
    """A Job; done_ago is how long ago it completed, or None for one still running."""
    conditions = [] if done_ago is None else [NS(type="Complete", status="True")]
    return NS(
        metadata=NS(name=name, namespace=namespace, uid=uid or f"uid-{namespace}-{name}", labels=labels,
                    creation_timestamp=NOW - dt.timedelta(days=10)),
        status=NS(conditions=conditions, completion_time=None if done_ago is None else NOW - done_ago))


class Clock:
    """A sleep that records instead of waiting."""
    def __init__(self):
        self.waits = []

    def sleep(self, seconds):
        self.waits.append(seconds)


class FakeBatch:
    """list_namespaced_job pages by `limit` over the Jobs it holds, with real
    continue tokens; delete_namespaced_job records every call."""
    def __init__(self, jobs_by_ns, deny=(), errors=None):
        self.jobs, self.deny, self.errors = jobs_by_ns, set(deny), errors or {}
        self.deleted, self.delete_calls, self.list_calls = [], [], []

    def list_namespaced_job(self, namespace, limit=None, _continue=None, **kw):
        self.list_calls.append((namespace, limit, _continue))
        if namespace in self.deny:
            raise api_error(403)
        items = self.jobs.get(namespace, [])
        start = int(_continue or 0)
        end = start + (limit or len(items))
        return page(items[start:end], str(end) if end < len(items) else None)

    def delete_namespaced_job(self, name, namespace, body=None, **kw):
        """Like the real server, read the dry run from the body only: a dry_run
        keyword (the query parameter) is ignored when a body is sent."""
        self.delete_calls.append((namespace, name, body))
        if (namespace, name) in self.errors:
            raise api_error(self.errors[(namespace, name)])
        if not (body and body.dry_run):
            self.deleted.append((namespace, name))


class FakeCore:
    def __init__(self, names):
        self.names = names

    def list_namespace(self, label_selector=None, limit=None, _continue=None, **kw):
        return page([NS(metadata=NS(name=n, uid=f"ns-{n}")) for n in self.names])


@pytest.fixture
def clock():
    return Clock()
