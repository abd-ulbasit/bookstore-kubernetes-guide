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


def test_a_resource_the_queue_does_not_cover_is_a_problem():
    ok, lines = quota.check({"cpu": Decimal(1), "example.com/gpu": Decimal(1)}, cluster_queue())
    assert not ok and "example.com/gpu: not covered" in lines[0]


def test_a_queue_with_no_groups_is_refused():
    ok, lines = quota.check(total(1), {"spec": {}})
    assert not ok and "no resource groups" in lines[0]
