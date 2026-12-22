import io
import json

import pytest
from kubernetes.client.exceptions import ApiException

from bksubmit import cli
from bksubmit.kueue import Kueue, listed
from conftest import FakeCO, api_error, doc, recorded


def sleep_free(**kw):
    return {"sleep": lambda s: None, "jitter": lambda: 0.0, **kw}


def run_submit(co, document, **kw):
    out = io.StringIO()
    retry = sleep_free()

    def patch(name, namespace, body, **p):
        return co.patch_namespaced_custom_object("g", "v", namespace, "jobsets", name, body, **p)

    code = cli.run_submit(Kueue(co, **retry), patch, document, "team", out, retry=retry, **kw)
    return code, out.getvalue()


def test_submit_creates_the_jobset_as_a_named_field_manager():
    co = FakeCO()
    code, text = run_submit(co, doc())
    assert code == 0 and "jobset/tune-1 created in team" in text
    name, body, kw = co.patches[0]
    assert kw["field_manager"] == "bksubmit" and kw["_content_type"] == "application/apply-patch+yaml"
    assert body["metadata"]["labels"]["kueue.x-k8s.io/queue-name"] == "research"


def test_a_create_answers_none_and_submit_reads_the_object_back():
    code, text = run_submit(FakeCO(), doc())
    assert code == 0 and "created" in text  # client 37.0.3 returns None for a 201


def test_submitting_the_same_spec_twice_is_unchanged():
    co = FakeCO()
    run_submit(co, doc())
    code, text = run_submit(co, doc())
    assert code == 0 and "jobset/tune-1 unchanged" in text


def test_a_dry_run_sends_dry_run_all_and_stores_nothing():
    co = FakeCO()
    code, text = run_submit(co, doc(), dry_run=True)
    assert code == 0 and co.patches[0][2]["dry_run"] == "All" and "tune-1" not in co.jobsets
    assert "the API server accepted jobset/tune-1 and stored nothing" in text


def test_a_tag_is_refused_before_any_call_to_the_api():
    co = FakeCO()
    code, text = run_submit(co, doc(image="busybox:1.36"))
    assert code == 2 and "refused: image" in text and co.patches == []


def test_a_gang_that_can_never_fit_is_refused_unless_allowed():
    co = FakeCO()
    code, text = run_submit(co, doc(workers=8))
    assert code == 2 and "can never fit" in text and co.patches == []
    code, _ = run_submit(co, doc(workers=8), allow_over_quota=True)
    assert code == 0 and len(co.patches) == 1


def test_an_unknown_priority_class_is_refused():
    code, text = run_submit(FakeCO(), doc(priority="research-urgent"))
    assert code == 2 and "no WorkloadPriorityClass research-urgent" in text


def test_a_namespace_with_two_queues_needs_one_named():
    code, text = run_submit(FakeCO(queues=("a", "b")), doc())
    assert code == 2 and "2 LocalQueues" in text
    code, _ = run_submit(FakeCO(queues=("a", "b")), doc(queue="b"))
    assert code == 0


def test_a_queue_named_in_the_spec_that_does_not_exist_lists_what_does():
    code, text = run_submit(FakeCO(), doc(queue="nope"))
    assert code == 2 and "found: research" in text


def test_a_field_conflict_is_reported_not_retried_and_nothing_is_forced():
    body = json.dumps({"details": {"causes": [
        {"field": ".spec.failurePolicy.maxRestarts", "message": "conflict with \"kubectl-edit\""}]}})
    co = FakeCO(patch_errors=[api_error(409, body=body)])
    code, text = run_submit(co, doc())
    assert code == 3 and "maxRestarts" in text and co.patches == []


def test_a_429_is_waited_out_and_the_apply_goes_through():
    co = FakeCO(patch_errors=[api_error(429, headers={"Retry-After": "1"})])
    code, _ = run_submit(co, doc())
    assert code == 0 and len(co.patches) == 1


def _clusterqueue_answers(co, status):
    """Make the fake's ClusterQueue GET fail as the API server would, other reads unchanged."""
    real = co.get_cluster_custom_object

    def get(g, v, plural, name, **kw):
        if plural == "clusterqueues":
            raise api_error(status, body='{"message": "clusterqueues.kueue.x-k8s.io is forbidden"}')
        return real(g, v, plural, name, **kw)
    co.get_cluster_custom_object = get
    return co


def test_a_forbidden_cluster_queue_skips_the_quota_check_and_says_so():
    co = _clusterqueue_answers(FakeCO(), 403)
    code, text = run_submit(co, doc())
    assert code == 0 and "quota check skipped: this identity cannot read the ClusterQueue team-cq" in text
    assert len(co.patches) == 1


def test_a_missing_cluster_queue_skips_the_quota_check_with_its_own_wording():
    co = _clusterqueue_answers(FakeCO(), 404)
    code, text = run_submit(co, doc())
    assert code == 0 and "which does not exist" in text and "cannot read" not in text


def test_a_cluster_queue_that_fails_with_a_500_is_not_hidden():
    co = _clusterqueue_answers(FakeCO(), 500)
    with pytest.raises(ApiException):
        run_submit(co, doc())


def test_the_list_follows_continue_tokens_through_an_empty_page():
    class Paged(FakeCO):
        def list_namespaced_custom_object(self, *a, limit=None, _continue=None, **kw):
            pages = {None: ([{"metadata": {"uid": "1"}}], "t1"), "t1": ([], "t2"),
                     "t2": ([{"metadata": {"uid": "2"}}], None)}
            items, token = pages[_continue]
            return {"items": items, "metadata": {"continue": token}}

    k = Kueue(Paged(), page_size=1)
    assert [i["metadata"]["uid"] for i in k.workloads("team")] == ["1", "2"]
    assert k.list_calls == 3


def test_listed_gives_paginate_the_shape_it_reads():
    page = listed(lambda *a, **kw: {"items": [{"metadata": {"uid": "u"}}],
                                    "metadata": {"continue": "tok"}})()
    assert page.items[0].metadata.uid == "u" and page.items[0].raw["metadata"]["uid"] == "u"
    assert page.metadata._continue == "tok"


def test_why_with_no_name_lists_every_workload_and_the_calls_it_took():
    r = recorded("running-borrowing")
    co = FakeCO(workloads=r["workloads"])
    out = io.StringIO()
    code = cli.run_why(Kueue(co, page_size=1, **sleep_free()), "team", None, out)
    text = out.getvalue()
    assert code == 0 and "JOBSET" in text and f"{len(r['workloads'])} workloads" in text
    assert f"read in {len(r['workloads'])} list call(s)" in text


def test_why_finds_the_workload_by_the_jobset_uid_label():
    r = recorded("pending-waiting-for-quota")
    co = FakeCO(jobsets=[r["jobset"]], workloads=r["workloads"])
    co.cq = r["cq"]
    out = io.StringIO()
    assert cli.run_why(Kueue(co, **sleep_free()), "team", r["jobset"]["metadata"]["name"], out) == 0
    assert "state       PENDING" in out.getvalue()


def test_why_for_a_jobset_that_does_not_exist_says_so_and_exits_2():
    out = io.StringIO()
    assert cli.run_why(Kueue(FakeCO(), **sleep_free()), "team", "ghost", out) == 2
    assert "no JobSet ghost in team" in out.getvalue()


def test_why_without_get_on_the_cluster_queue_still_answers_and_omits_the_queue_lines():
    r = recorded("pending-waiting-for-quota")
    queue = r["workload"]["spec"]["queueName"]
    co = _clusterqueue_answers(FakeCO(queues=(queue,), jobsets=[r["jobset"]],
                                      workloads=r["workloads"]), 403)
    out = io.StringIO()
    assert cli.run_why(Kueue(co, **sleep_free()), "team", r["jobset"]["metadata"]["name"], out) == 0
    text = out.getvalue()
    assert "state       PENDING" in text and "\nqueue " not in text and "admitted," not in text
