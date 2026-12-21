import json

import pytest
from conftest import NS, api_error, page

import kube_ops


def items(*names):
    return [NS(metadata=NS(name=n, uid=f"uid-{n}")) for n in names]


def test_paginate_follows_the_continue_token_not_the_item_count():
    pages = [page(items("a", "b"), "t1"), page([], "t2"), page(items("c"), None)]
    seen = []

    def list_fn(limit=None, _continue=None):
        seen.append(_continue)
        return pages.pop(0)

    assert [i.metadata.name for i in kube_ops.paginate(list_fn, limit=2)] == ["a", "b", "c"]
    assert seen == [None, "t1", "t2"]   # an empty middle page did not end the list


def test_paginate_restarts_once_after_410_and_does_not_repeat_items():
    script = [page(items("a", "b"), "t1"), api_error(410),
              page(items("a", "b"), "u1"), page(items("c"), None)]

    def list_fn(limit=None, _continue=None):
        step = script.pop(0)
        if isinstance(step, Exception):
            raise step
        return step

    assert [i.metadata.name for i in kube_ops.paginate(list_fn, limit=2)] == ["a", "b", "c"]


def test_paginate_gives_up_on_a_second_410():
    def list_fn(limit=None, _continue=None):
        raise api_error(410)

    with pytest.raises(Exception) as err:
        list(kube_ops.paginate(list_fn))
    assert err.value.status == 410


def test_429_waits_for_retry_after_then_succeeds(clock):
    calls = []

    def fn():
        calls.append(1)
        if len(calls) < 3:
            raise api_error(429, headers={"Retry-After": "7"})
        return "ok"

    assert kube_ops.call_with_retry(fn, sleep=clock.sleep) == "ok"
    assert clock.waits == [7.0, 7.0]


def test_429_without_a_header_backs_off_exponentially_with_a_cap(clock):
    def fn():
        raise api_error(429)

    with pytest.raises(Exception) as err:
        kube_ops.call_with_retry(fn, attempts=6, base=1, cap=4, sleep=clock.sleep, jitter=lambda: 1.0)
    assert err.value.status == 429
    assert clock.waits == [1, 2, 4, 4, 4]     # five waits for six attempts


def test_other_errors_are_not_retried(clock):
    calls = []

    def fn():
        calls.append(1)
        raise api_error(403)

    with pytest.raises(Exception):
        kube_ops.call_with_retry(fn, sleep=clock.sleep)
    assert len(calls) == 1 and clock.waits == []


def test_a_409_on_write_rereads_before_the_next_attempt(clock):
    store = {"rv": 1, "value": 0}
    writes = []

    def read():
        return NS(rv=store["rv"], value=store["value"])

    def write(obj):
        writes.append(obj.rv)
        if len(writes) == 1:
            store["rv"] += 1        # someone else wrote between our read and write
            raise api_error(409)
        store["value"] = obj.value

    def mutate(obj):
        obj.value += 1

    kube_ops.update_with_retry(read, mutate, write, sleep=clock.sleep)
    assert writes == [1, 2]         # the second attempt saw the newer version
    assert store["value"] == 1


def test_apply_sends_the_manager_and_the_apply_content_type():
    sent = {}

    def patch(name, namespace, body, **kw):
        sent.update(name=name, body=body, **kw)
        return "applied"

    out = kube_ops.apply(patch, "cm", "ns", {"kind": "ConfigMap"}, "ops-script", dry_run=True)
    assert out == "applied"
    assert sent["field_manager"] == "ops-script"
    assert sent["_content_type"] == "application/apply-patch+yaml"
    assert sent["dry_run"] == "All" and sent["force"] is None


def test_a_409_from_apply_is_a_field_conflict_and_is_not_retried(clock):
    calls = []
    body = json.dumps({"details": {"causes": [
        {"reason": "FieldManagerConflict", "message": 'conflict with "kubectl" using v1: .data.level'}]}})

    def patch(name, namespace, body_, **kw):
        calls.append(1)
        raise api_error(409, body=body)

    with pytest.raises(kube_ops.FieldConflict) as err:
        kube_ops.apply(patch, "cm", "ns", {}, "ops-script", sleep=clock.sleep)
    assert 'conflict with "kubectl"' in str(err.value)
    assert len(calls) == 1
