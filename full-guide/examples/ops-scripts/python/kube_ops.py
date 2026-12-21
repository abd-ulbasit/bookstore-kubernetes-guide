"""Small, reusable helpers for scripts that talk to the Kubernetes API with the
official Python client: paged lists, retries on 429 and 409, and server-side
apply with a field manager. Nothing here knows about Jobs or ConfigMaps.

Every function takes the client call as an argument, so a test can pass a fake
and no cluster is needed. 08.08 explains each helper.
"""
import json
import random
import time

from kubernetes.client.exceptions import ApiException

APPLY_PATCH = "application/apply-patch+yaml"


class FieldConflict(Exception):
    """A server-side apply was refused because another manager owns a field."""

    def __init__(self, causes):
        self.causes = causes
        super().__init__("; ".join(causes) or "field conflict")


def retry_after_seconds(exc, default):
    """The Retry-After header of a 429, in seconds, or the default."""
    value = (exc.headers or {}).get("Retry-After")
    try:
        return max(0.0, float(value))
    except (TypeError, ValueError):
        return default


def call_with_retry(fn, *args, attempts=6, base=0.5, cap=20.0, retry_statuses=(429,),
                    sleep=time.sleep, jitter=random.random, **kwargs):
    """Call fn(*args, **kwargs). On a status in retry_statuses wait and try again.

    The wait honours the server's Retry-After header, and otherwise doubles from
    base up to cap, with jitter so many clients do not retry in step. After the
    last attempt the ApiException is raised unchanged. Other errors are raised
    at once: a 403 or a 404 will not change by waiting.
    """
    for attempt in range(1, attempts + 1):
        try:
            return fn(*args, **kwargs)
        except ApiException as exc:
            if exc.status not in retry_statuses or attempt == attempts:
                raise
            delay = min(cap, base * 2 ** (attempt - 1))
            wait = retry_after_seconds(exc, delay * (0.5 + jitter() / 2))
            sleep(min(wait, cap))


def paginate(list_fn, *args, limit=200, **kwargs):
    """Yield every item of a list call, one page of `limit` at a time.

    The loop follows the continue token, never the item count: a page may hold
    fewer than `limit` items, even none, and still have a next page. A 410 Gone
    means the token expired mid-list; the list then restarts once from the
    beginning, and items already yielded (by UID) are not yielded again.
    """
    seen, restarts, token = set(), 0, None
    while True:
        try:
            page = call_with_retry(list_fn, *args, limit=limit, _continue=token, **kwargs)
        except ApiException as exc:
            if exc.status == 410 and restarts < 1:
                restarts, token = restarts + 1, None
                continue
            raise
        for item in page.items:
            uid = item.metadata.uid
            if uid in seen:
                continue
            seen.add(uid)
            yield item
        token = page.metadata._continue
        if not token:
            return


def update_with_retry(read, mutate, write, attempts=5, **retry):
    """Read-modify-write that survives 409 Conflict.

    A 409 on a write means the object changed since it was read. Waiting does
    not fix that; reading again does. So each attempt reads, applies `mutate` to
    the fresh object, and writes it back.
    """
    for attempt in range(1, attempts + 1):
        obj = call_with_retry(read, **retry)
        mutate(obj)
        try:
            return call_with_retry(write, obj, **retry)
        except ApiException as exc:
            if exc.status != 409 or attempt == attempts:
                raise


def apply(patch_fn, name, namespace, body, field_manager, force=False, dry_run=False, **retry):
    """Server-side apply of `body` as `field_manager`.

    patch_fn is a typed patch call such as CoreV1Api.patch_namespaced_config_map.
    A 409 here is a field conflict, not a stale read: retrying the same request
    gets the same answer, so it raises FieldConflict with the server's message
    for each field and manager. force=True takes those fields over.
    """
    try:
        return call_with_retry(
            patch_fn, name, namespace, body,
            field_manager=field_manager, force=force or None,
            dry_run="All" if dry_run else None,
            _content_type=APPLY_PATCH, **retry)
    except ApiException as exc:
        if exc.status != 409:
            raise
        try:
            causes = [f'{c.get("field", "")}: {c.get("message", "")}'.strip(": ")
                      for c in json.loads(exc.body)["details"]["causes"]]
        except (TypeError, ValueError, KeyError):
            causes = [str(exc.reason)]
        raise FieldConflict(causes) from exc
