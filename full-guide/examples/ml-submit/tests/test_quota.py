from decimal import Decimal

import pytest

from bksubmit import quota
from conftest import cluster_queue


@pytest.mark.parametrize("res, value, text", [
    ("cpu", Decimal("0.5"), "500m"), ("cpu", Decimal(2), "2"), ("cpu", Decimal("1.5"), "1500m"),
    ("memory", Decimal(2**30), "1Gi"), ("memory", Decimal(64 * 2**20), "64Mi"),
    ("memory", Decimal(1000), "1000"),
])
def test_fmt(res, value, text):
    assert quota.fmt(res, value) == text


def total(cpu, mem=2**20):
    return {"cpu": Decimal(cpu), "memory": Decimal(mem)}


def test_a_gang_within_nominal_plus_borrowing_fits():
    ok, lines = quota.check(total("1.5"), cluster_queue("1", "500m"))
    assert ok and lines == ["fits flavor f"]


def test_a_gang_above_nominal_plus_borrowing_can_never_fit_and_the_line_says_by_how_much():
    ok, lines = quota.check(total("2"), cluster_queue("1", "500m"))
    assert not ok
    assert lines == ["cpu: asks 2, the most this queue can hold is 1500m "
                     "(nominal 1 + borrowingLimit 500m)"]


def test_without_a_borrowing_limit_the_cohort_decides_and_the_check_does_not_refuse():
    ok, _ = quota.check(total("64"), cluster_queue("1", None))
    assert ok


def test_a_queue_with_no_cohort_cannot_borrow_so_a_missing_limit_means_nominal_only():
    ok, lines = quota.check(total("2"), cluster_queue("1", None, cohort=None))
    assert not ok
    assert lines == ["cpu: asks 2, the most this queue can hold is 1 "
                     "(nominal; the queue has no cohort to borrow from)"]
    assert quota.check(total("1"), cluster_queue("1", None, cohort=None))[0]


def test_a_queue_with_no_cohort_still_honours_an_explicit_borrowing_limit_as_written():
    ok, _ = quota.check(total("1.5"), cluster_queue("1", "500m", cohort=None))
    assert ok


def test_a_resource_the_queue_does_not_cover_is_a_problem():
    ok, lines = quota.check({"cpu": Decimal(1), "example.com/gpu": Decimal(1)}, cluster_queue())
    assert not ok and "example.com/gpu: not covered" in lines[0]


def test_a_queue_with_no_groups_is_refused():
    ok, lines = quota.check(total(1), {"spec": {}})
    assert not ok and "no resource groups" in lines[0]


def two_groups(gpu_nominal="8", gpu_borrow=None):
    """cpu and memory in one group, GPUs in another with two flavors: the usual layout."""
    gpu = {"name": "nvidia.com/gpu", "nominalQuota": gpu_nominal}
    if gpu_borrow is not None:
        gpu["borrowingLimit"] = gpu_borrow
    cq = cluster_queue()
    cq["spec"]["resourceGroups"] = [
        {"coveredResources": ["cpu", "memory"], "flavors": [{"name": "cpu-f", "resources": [
            {"name": "cpu", "nominalQuota": "4"}, {"name": "memory", "nominalQuota": "8Gi"}]}]},
        {"coveredResources": ["nvidia.com/gpu"], "flavors": [
            {"name": "t4", "resources": [{**gpu, "nominalQuota": "2"}]},
            {"name": "a100", "resources": [gpu]}]},
    ]
    return cq


def test_each_resource_is_judged_against_the_flavors_of_its_own_group():
    want = {**total(2, 4 * 2**30), "nvidia.com/gpu": Decimal(2)}
    ok, lines = quota.check(want, two_groups())
    assert ok and lines == ["fits flavors cpu-f, t4"]


def test_a_gpu_ask_that_only_a_later_flavor_of_its_group_can_hold_still_fits():
    want = {**total(1), "nvidia.com/gpu": Decimal(6)}
    ok, lines = quota.check(want, two_groups(gpu_borrow="1"))
    assert ok and lines == ["fits flavors cpu-f, a100"]


def test_a_gpu_ask_above_every_flavor_of_its_group_is_refused_and_names_each_flavor():
    want = {**total(1), "nvidia.com/gpu": Decimal(9)}
    ok, lines = quota.check(want, two_groups(gpu_borrow="0"))
    assert not ok
    assert len(lines) == 2 and lines[0].startswith("flavor t4: nvidia.com/gpu: asks 9")
    assert lines[1].startswith("flavor a100: nvidia.com/gpu: asks 9")


def test_a_cpu_ask_is_not_refused_for_a_gpu_flavor_that_does_not_list_cpu():
    ok, lines = quota.check(total(1), two_groups())
    assert ok and lines == ["fits flavor cpu-f"]
