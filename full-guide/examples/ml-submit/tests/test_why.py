"""why reads Kueue's own conditions. Most cases are recorded objects (fixtures/); the ones
marked constructed edit a recorded object, for a state the lab did not reach."""
import copy

import pytest

from bksubmit import why
from conftest import recorded


def verdict(name, **kw):
    r = recorded(name)
    known = {w["metadata"]["uid"]: w for w in r["workloads"]}
    return why.explain(r["workload"], cq=r["cq"], jobset=r["jobset"], known=known, **kw), r


def set_condition(wl, kind, status, reason, message=""):
    wl = copy.deepcopy(wl)
    conds = [c for c in wl["status"]["conditions"] if c["type"] != kind]
    conds.append({"type": kind, "status": status, "reason": reason, "message": message})
    wl["status"]["conditions"] = conds
    return wl


def test_a_running_job_that_borrows_says_how_much_and_up_to_what_limit():
    v, r = verdict("running-borrowing")
    assert v.state == "running"
    text = "\n".join(why.render(v, jobset=r["jobset"], wl=r["workload"]))
    assert "borrowed from the cohort (limit 500m)" in text
    assert "priority research-low = 100" in text


def test_a_job_waiting_for_quota_quotes_kueue_and_says_how_much_more_is_needed():
    v, _ = verdict("pending-waiting-for-quota")
    assert (v.state, v.reason) == ("pending", "WaitingForQuota")
    assert dict(v.details)["kueue says"].endswith("500m more needed")
    assert "wait for a running job" in v.advice


def test_a_gang_over_nominal_plus_borrowing_is_called_unadmittable():
    v, _ = verdict("pending-exceeds-max-quota")
    assert v.reason == "ExceedsMaxQuota"
    assert "can never be admitted" in v.headline
    assert "fewer workers" in v.advice


def test_a_preempted_job_names_its_preemptor_and_the_reason():
    v, _ = verdict("evicted-preempted")
    assert v.state == "evicted"
    assert "preempted by hi-1 (priority 1000)" in v.headline
    assert "prioritization in the ClusterQueue (InClusterQueue)" in v.headline
    assert dict(v.details)["now"].startswith("back in the queue, waiting for quota")


def test_a_job_whose_pods_are_still_stopping_is_evicting_and_still_holds_quota():
    v, _ = verdict("evicting-preempted")
    assert v.state == "evicting" and v.reason == "Preempted"
    assert "being evicted: preempted by hi-1 (priority 1000)" in v.headline


def test_a_preemptor_in_another_namespace_cannot_be_named_and_the_text_says_so():
    r = recorded("evicted-preempted")
    v = why.explain(r["workload"], cq=r["cq"], jobset=r["jobset"], known={})
    assert "a workload outside this namespace" in v.headline


def test_a_finished_job_has_nothing_left_to_do():
    v, _ = verdict("finished")
    assert (v.state, v.reason, v.advice) == ("finished", "Succeeded", "nothing to do")


def test_a_job_waiting_on_an_admission_check_names_the_check_and_its_state():
    v, _ = verdict("waiting-admission-check")
    assert v.state == "waiting" and "p12-03-manual-check" in v.headline
    assert ("check", "p12-03-manual-check: Pending") in v.details


def test_constructed_quota_held_for_another_reason_does_not_blame_a_check():
    r = recorded("waiting-admission-check")
    wl = set_condition(r["workload"], "Admitted", "False", "PendingDelayedTopologyRequests",
                       "topology still to be assigned")
    v = why.explain(wl, cq=r["cq"])
    assert v.state == "waiting" and v.reason == "PendingDelayedTopologyRequests"
    assert "check(s)" not in v.headline and "check controller" not in v.advice
    assert ("kueue says", "topology still to be assigned") in v.details


def test_the_topology_advice_points_at_the_topology_chapter():
    assert "12.25" in why.PENDING["TopologyPlacementFailed"][1]


def test_constructed_a_queue_with_a_cpu_group_and_a_gpu_group_lists_every_flavor():
    r = recorded("running-borrowing")
    cq = copy.deepcopy(r["cq"])
    cq["spec"]["resourceGroups"].append({"coveredResources": ["nvidia.com/gpu"], "flavors": [
        {"name": "a100", "resources": [{"name": "nvidia.com/gpu", "nominalQuota": "8"}]},
        {"name": "t4", "resources": [{"name": "nvidia.com/gpu", "nominalQuota": "4"}]}]})
    text = "\n".join(why.queue_lines(cq))
    assert "nvidia.com/gpu (a100): 0 reserved of 8 nominal" in text
    assert "nvidia.com/gpu (t4): 0 reserved of 4 nominal" in text
    assert "cpu (" in text and "memory (" in text


def test_constructed_admitted_but_pods_not_ready_says_so():
    r = recorded("running-borrowing")
    wl = set_condition(r["workload"], "PodsReady", "False", "WaitForStart")
    v = why.explain(wl, cq=r["cq"])
    assert v.state == "running" and "Pods not ready yet (WaitForStart)" in v.headline


def test_constructed_a_deactivated_workload():
    r = recorded("pending-waiting-for-quota")
    wl = copy.deepcopy(r["workload"])
    wl["spec"]["active"] = False
    v = why.explain(wl)
    assert (v.state, v.reason) == ("stopped", "Deactivated")
    assert "ask the platform team" in v.advice and "your Role cannot" in v.advice
    assert ("kueue says",) not in [(k,) for k, _ in v.details]  # no Evicted condition, no detail


def test_constructed_a_deactivated_workload_says_kueues_reason_from_the_evicted_condition():
    r = recorded("pending-waiting-for-quota")
    wl = copy.deepcopy(r["workload"])
    wl["spec"]["active"] = False
    wl["status"]["conditions"].append({
        "type": "Evicted", "status": "True", "reason": "DeactivatedDueToAdmissionCheck",
        "message": "The workload is deactivated due to a rejected admission check"})
    v = why.explain(wl)
    assert ("kueue says", "DeactivatedDueToAdmissionCheck: The workload is deactivated due to a "
            "rejected admission check") in v.details


@pytest.mark.parametrize("reason, words", [
    ("NoMatchingFlavor", "node selector"),
    ("Misconfigured", "missing"),
    ("Suspended", "stop policy"),
    ("WaitingForPreemptedWorkloads", "preempted"),
    ("TopologyPlacementFailed", "topology"),
    ("WaitingForPodsReady", "ready"),
    ("PendingEvaluation", "not looked"),
    ("Pending", "older Kueue"),
])
def test_constructed_each_documented_pending_reason_has_its_own_words(reason, words):
    r = recorded("pending-waiting-for-quota")
    wl = set_condition(r["workload"], "QuotaReserved", "False", reason, "from kueue")
    v = why.explain(wl)
    assert words in v.headline and v.reason == reason


def test_constructed_an_unknown_reason_is_passed_through_not_hidden():
    r = recorded("pending-waiting-for-quota")
    wl = set_condition(r["workload"], "QuotaReserved", "False", "SomethingNew", "from kueue")
    v = why.explain(wl)
    assert "SomethingNew" in v.headline and ("kueue says", "from kueue") in v.details


def test_no_workload_and_no_queue_label_means_kueue_does_not_manage_the_job():
    js = {"metadata": {"name": "x", "labels": {}}}
    v = why.explain(None, jobset=js)
    assert v.state == "unmanaged" and "queue-name" in v.headline


def test_no_workload_yet_with_the_label_means_wait_or_check_the_controller():
    js = {"metadata": {"name": "x", "labels": {"kueue.x-k8s.io/queue-name": "research"}}}
    assert why.explain(None, jobset=js).reason == "NoWorkload"


def test_the_rendered_lines_start_with_stable_words():
    v, r = verdict("pending-waiting-for-quota")
    starts = [line.split()[0] for line in why.render(v, jobset=r["jobset"], wl=r["workload"])]
    assert starts[0] == "jobset" and starts[1] == "state" and starts[-1] == "next"
