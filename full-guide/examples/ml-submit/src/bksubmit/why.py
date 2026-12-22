"""Read a Workload's conditions and say why a job is pending, running or gone.

Pure: the Workload, ClusterQueue, LocalQueue and JobSet are dicts as the API returns them.
The reasons are Kueue v0.21.1's (apis/kueue/v1beta2/workload_types.go). Kueue sets the
fine-grained QuotaReserved reasons (WaitingForQuota, ExceedsMaxQuota, ...) when the
UnadmittedWorkloadsObservability gate is on, which is the default from v0.20; with the gate
off the reason is the older "Pending", which this module reports with the message only.
"""
import re
from collections import namedtuple

from kubernetes.utils import parse_quantity

from bksubmit import quota

Verdict = namedtuple("Verdict", "state reason headline details advice")

# QuotaReserved=False reasons: (what it means, what to do).
PENDING = {
    "WaitingForQuota": (
        "waiting for quota: the queue and its cohort have too little unused quota right now",
        "wait for a running job of this queue or cohort to finish, or ask for less"),
    "ExceedsMaxQuota": (
        "can never be admitted as written: the gang asks for more than the queue's nominal "
        "quota plus its borrowing limit",
        "submit fewer workers or smaller requests, or ask the platform team for more quota"),
    "NoMatchingFlavor": (
        "no resource flavor of the queue matches the job's node selector or tolerations",
        "remove the selector, or ask for the flavor"),
    "Misconfigured": (
        "the LocalQueue or ClusterQueue is missing",
        "ask the platform team: the queue name in the job points at nothing"),
    "Suspended": (
        "the LocalQueue or ClusterQueue has a stop policy set",
        "the queue is paused on purpose; ask the platform team when it resumes"),
    "WaitingForPreemptedWorkloads": (
        "waiting for the jobs being preempted for it to release their quota",
        "nothing to do; the victims are stopping"),
    "TopologyPlacementFailed": (
        "the gang's topology request cannot be placed on the cluster as it is now",
        "relax the topology level, or wait for nodes to free up (12.25, topology-aware placement)"),
    "WaitingForPodsReady": (
        "waiting for an earlier job's Pods to become ready (the queue admits one gang at a time)",
        "nothing to do; it starts when the earlier job is ready or times out"),
    "PendingEvaluation": (
        "Kueue has not looked at it yet",
        "wait a few seconds, then run why again"),
    "Pending": (
        "pending (an older Kueue reports no finer reason)",
        "read the message"),
}

PREEMPTED_RE = re.compile(r"workload \(UID: (?P<uid>[^,]+), JobUID: (?P<job>[^)]+)\) due to "
                          r"(?P<why>[^;]+)")


def _conds(wl):
    return {c["type"]: c for c in (wl.get("status") or {}).get("conditions", [])}


def _true(conds, kind):
    return kind in conds and conds[kind]["status"] == "True"


def queue_lines(cq):
    """One line per resource of every flavor of every group: use, nominal, borrowing."""
    if not cq:
        return []
    lines = []
    reserved = (cq.get("status") or {}).get("flavorsReservation", [])
    status = {(f["name"], r["name"]): r for f in reserved for r in f.get("resources", [])}
    groups = quota.limits(cq)
    several = sum(len(flavors) for flavors in groups) > 1
    for flavors in groups:
        for flavor, res in flavors.items():
            for name, (nominal, borrow_limit) in res.items():
                used = status.get((flavor, name), {})
                total, borrowed = used.get("total", "0"), used.get("borrowed", "0")
                label = f"{name} ({flavor})" if several else name
                text = (f"{label}: {quota.fmt(name, parse_quantity(total))} reserved of "
                        f"{quota.fmt(name, nominal)} nominal")
                if parse_quantity(borrowed) > 0:
                    cap = quota.fmt(name, borrow_limit) if borrow_limit is not None else "none"
                    text += (f", {quota.fmt(name, parse_quantity(borrowed))} borrowed from the "
                             f"cohort (limit {cap})")
                lines.append(text)
    st = cq.get("status") or {}
    lines.append(f"{st.get('admittedWorkloads', 0)} admitted, "
                 f"{st.get('pendingWorkloads', 0)} pending in {cq['metadata']['name']}")
    return lines


def _asks(wl):
    out = []
    for ps in (wl.get("status") or {}).get("resourceRequests", []):
        out.append(", ".join(f"{k} {v}" for k, v in ps["resources"].items()))
    return "; ".join(out)


def _preemptor(msg, known):
    """Who preempted this job, from the Preempted message, if it sits in a namespace we can read."""
    m = PREEMPTED_RE.search(msg or "")
    if not m:
        return None, msg
    other = (known or {}).get(m["uid"])
    who = "a workload outside this namespace" if other is None else (
        f"{next((o['name'] for o in other['metadata'].get('ownerReferences', [])), '?')} "
        f"(priority {other['spec'].get('priority')})")
    return who, m["why"]


def explain(wl, cq=None, lq=None, jobset=None, known=None):
    """The Verdict for one job. `known` maps Workload UID to Workload, for naming a preemptor."""
    if wl is None:
        labels = ((jobset or {}).get("metadata") or {}).get("labels") or {}
        if "kueue.x-k8s.io/queue-name" not in labels:
            return Verdict("unmanaged", "NoQueueLabel",
                           "no Workload: the JobSet has no kueue.x-k8s.io/queue-name label, "
                           "so Kueue does not manage it", [],
                           "submit it with submit, which sets the label")
        return Verdict("pending", "NoWorkload", "no Workload yet: Kueue has not seen the JobSet",
                       [], "wait a few seconds; if it stays, the Kueue controller is not running")
    c = _conds(wl)
    details = []
    asks = _asks(wl)
    if asks:
        details.append(("asks", asks))
    if _true(c, "Finished"):
        return Verdict("finished", c["Finished"]["reason"], "finished: " + c["Finished"]["message"],
                       details, "nothing to do")
    if wl["spec"].get("active") is False:
        if "Evicted" in c:
            # Kueue's own reason says who or what deactivated it (a person, a PodsReady
            # timeout, a rejected check); the researcher's Role cannot read more than this.
            details.append(("kueue says", f"{c['Evicted'].get('reason', 'Evicted')}: "
                                          f"{c['Evicted'].get('message', '')}".rstrip(": ")))
        return Verdict("stopped", "Deactivated", "deactivated: spec.active is false, so Kueue "
                       "will not admit it", details, "ask the platform team to set spec.active "
                       "back to true (your Role cannot), or delete the JobSet and submit it again")
    q = queue_lines(cq)
    if q:
        details.append(("queue", q))
    cause = _eviction(c, known) if _true(c, "Evicted") else None
    if cause and _true(c, "QuotaReserved"):
        # Kueue has set Evicted but the Pods are still stopping and the quota is still held.
        return Verdict("evicting", c["Evicted"]["reason"], f"being evicted: {cause}", details,
                       "nothing to do: its Pods are stopping, and Kueue requeues it")
    if _true(c, "Admitted"):
        ready = c.get("PodsReady", {})
        extra = "" if ready.get("status") == "True" else (
            f"; Pods not ready yet ({ready.get('reason', 'unknown')})")
        return Verdict("running", "Admitted", "admitted: it holds quota" + extra, details,
                       "nothing to do")
    if _true(c, "QuotaReserved"):
        waiting = [a for a in (wl.get("status") or {}).get("admissionChecks", [])
                   if a.get("state") != "Ready"]
        for a in waiting:
            details.append(("check", f"{a['name']}: {a['state']}"
                            + (f" ({a['message']})" if a.get("message") else "")))
        reason = c.get("Admitted", {}).get("reason", "UnsatisfiedAdmissionChecks")
        if reason != "UnsatisfiedAdmissionChecks":
            # Quota is held but something else blocks admission, for example
            # PendingDelayedTopologyRequests: say Kueue's reason, not a check's name.
            if c.get("Admitted", {}).get("message"):
                details.append(("kueue says", c["Admitted"]["message"]))
            return Verdict("waiting", reason, f"quota is reserved, but not admitted yet ({reason})",
                           details, "read the message")
        names = ", ".join(a["name"] for a in waiting) or "unknown"
        return Verdict("waiting", reason,
                       f"quota is reserved, but admission check(s) {names} have not passed",
                       details, "an admission check is outside your job: ask who runs "
                       f"the check controller ({names})")
    qr = c.get("QuotaReserved", {})
    reason = qr.get("reason", "Unknown")
    meaning, advice = PENDING.get(reason, (f"pending with reason {reason}", "read the message"))
    if qr.get("message"):
        details.append(("kueue says", qr["message"]))
    if cause:
        details.insert(0, ("now", f"back in the queue, {meaning}"))
        return Verdict("evicted", reason, cause, details, advice)
    return Verdict("pending", reason, meaning, details, advice)


def _eviction(c, known):
    """Why Kueue evicted the job, in words. A preemption names the preemptor if it can be read."""
    ev = c["Evicted"]
    who, because = _preemptor(c.get("Preempted", {}).get("message"), known)
    if ev["reason"] == "Preempted" and who:
        return f"preempted by {who}: {because} ({c['Preempted'].get('reason', '')})"
    return f"{ev['reason']}: {ev['message']}"


def render(verdict, jobset=None, wl=None, lq=None):
    """Lines for people. The first words of each line are stable: the lab greps them."""
    lines = []
    if jobset is not None:
        name = jobset["metadata"]["name"]
        extra = ""
        if wl is not None:
            ref = wl["spec"].get("priorityClassRef", {}).get("name", "none")
            extra = (f" (workload {wl['metadata']['name']}, queue {wl['spec'].get('queueName')}"
                     f", priority {ref} = {wl['spec'].get('priority')})")
        lines.append(f"jobset      {name}{extra}")
    lines.append(f"state       {verdict.state.upper()}: {verdict.headline}")
    for key, val in verdict.details:
        for i, text in enumerate(val if isinstance(val, list) else [val]):
            lines.append(f"{key if i == 0 else '':<12}{text}")
    lines.append(f"next        {verdict.advice}")
    return lines
