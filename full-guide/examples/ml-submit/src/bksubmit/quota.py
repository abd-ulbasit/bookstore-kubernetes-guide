"""Quantities and the quota check. Pure: a ClusterQueue is a dict as the API returns it."""
from decimal import Decimal

from kubernetes.utils import parse_quantity


def fmt(resource, value):
    """A quantity for people: millicores below 1 cpu, binary units for memory."""
    value = Decimal(value)
    if resource == "memory":
        for unit, size in (("Gi", 2**30), ("Mi", 2**20), ("Ki", 2**10)):
            if value >= size and value % size == 0:
                return f"{int(value // size)}{unit}"
        return f"{int(value)}"
    if value == value.to_integral_value():
        return f"{int(value)}"
    return f"{int(value * 1000)}m"


def limits(cq):
    """What one ClusterQueue can give a workload, by flavor and resource.

    Returns {flavor: {resource: (nominal, borrowing_limit_or_None)}}. A missing
    borrowingLimit means the cohort decides: the most this queue could hold is not
    known from here, and the check must not refuse on it.
    """
    out = {}
    for group in cq.get("spec", {}).get("resourceGroups", []):
        for flavor in group.get("flavors", []):
            res = out.setdefault(flavor["name"], {})
            for r in flavor.get("resources", []):
                bl = r.get("borrowingLimit")
                res[r["name"]] = (parse_quantity(r["nominalQuota"]),
                                  parse_quantity(bl) if bl is not None else None)
    return out


def check(total, cq):
    """Compare the gang's total requests with the most the ClusterQueue could give it.

    Returns (ok, lines). Advisory: Kueue decides. A request within nominal quota plus the
    borrowing limit may still wait for quota; one above it can never be admitted.
    """
    per_flavor = limits(cq)
    if not per_flavor:
        return False, ["the ClusterQueue has no resource groups"]
    lines = []
    for flavor, res in per_flavor.items():
        problems = []
        for name, want in total.items():
            if name not in res:
                problems.append(f"{name}: not covered by flavor {flavor}")
                continue
            nominal, borrow = res[name]
            if borrow is not None and want > nominal + borrow:
                problems.append(
                    f"{name}: asks {fmt(name, want)}, the most this queue can hold is "
                    f"{fmt(name, nominal + borrow)} (nominal {fmt(name, nominal)} "
                    f"+ borrowingLimit {fmt(name, borrow)})")
        if not problems:
            return True, [f"fits flavor {flavor}"]
        lines.extend(problems)
    return False, lines
