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
    """What one ClusterQueue can give a workload: one dict per resource group.

    Each group is {flavor: {resource: (nominal, borrowing_limit_or_None)}}. A resource is
    judged against the flavors of the group that covers it, never against another group's
    (cpu and memory usually sit in one group and nvidia.com/gpu in another). A missing
    borrowingLimit means the cohort decides: the most this queue could hold is not known
    from here, and the check must not refuse on it (`check` treats a queue with no
    cohortName differently: it has nobody to borrow from).
    """
    out = []
    for group in cq.get("spec", {}).get("resourceGroups", []):
        flavors = {}
        for flavor in group.get("flavors", []):
            res = flavors.setdefault(flavor["name"], {})
            for r in flavor.get("resources", []):
                bl = r.get("borrowingLimit")
                res[r["name"]] = (parse_quantity(r["nominalQuota"]),
                                  parse_quantity(bl) if bl is not None else None)
        out.append(flavors)
    return out


def _over(want, res, cohort=True):
    """What keeps this flavor from ever holding the gang's requests: a list of problems.

    Without a cohort a queue cannot borrow, so a missing borrowingLimit is a limit of zero.
    """
    problems = []
    for name, value in want.items():
        if name not in res:
            problems.append(f"{name}: not covered by this flavor")
            continue
        nominal, borrow = res[name]
        if borrow is None and not cohort:
            if value > nominal:
                problems.append(
                    f"{name}: asks {fmt(name, value)}, the most this queue can hold is "
                    f"{fmt(name, nominal)} (nominal; the queue has no cohort to borrow from)")
            continue
        if borrow is not None and value > nominal + borrow:
            problems.append(
                f"{name}: asks {fmt(name, value)}, the most this queue can hold is "
                f"{fmt(name, nominal + borrow)} (nominal {fmt(name, nominal)} "
                f"+ borrowingLimit {fmt(name, borrow)})")
    return problems


def check(total, cq):
    """Compare the gang's total requests with the most the ClusterQueue could give it.

    Returns (ok, lines). Advisory: Kueue decides. A request within nominal quota plus the
    borrowing limit may still wait for quota; one above it can never be admitted. Each
    resource group is judged on its own: it needs one flavor that can hold every request
    the group covers, as Kueue assigns one flavor per group.
    """
    groups = limits(cq)
    cohort = bool(cq.get("spec", {}).get("cohortName"))
    if not groups:
        return False, ["the ClusterQueue has no resource groups"]
    covered = {name for flavors in groups for res in flavors.values() for name in res}
    lines = [f"{name}: not covered by any resource group of the queue"
             for name in total if name not in covered]
    chosen = []
    for flavors in groups:
        want = {n: v for n, v in total.items() if any(n in res for res in flavors.values())}
        if not want:
            continue
        failed = []
        for flavor, res in flavors.items():
            problems = _over(want, res, cohort)
            if not problems:
                chosen.append(flavor)
                break
            failed.extend(f"flavor {flavor}: {p}" if len(flavors) > 1 else p for p in problems)
        else:
            lines.extend(failed)
    if lines:
        return False, lines
    return True, [f"fits flavor{'s' if len(chosen) > 1 else ''} {', '.join(chosen)}"]
