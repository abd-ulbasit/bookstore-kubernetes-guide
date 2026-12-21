import datetime as dt
import json

import pytest
from conftest import NOW, FakeBatch, FakeCore, job

import clean_jobs

HOUR = dt.timedelta(hours=1)


def args(*extra):
    return clean_jobs.argparse.Namespace(
        older_than=HOUR, dry_run="--dry-run" in extra, namespace=None, page_size=2)


def lines(capsys):
    return [json.loads(x) for x in capsys.readouterr().out.splitlines()]


def test_parse_age():
    assert clean_jobs.parse_age("90s") == dt.timedelta(seconds=90)
    assert clean_jobs.parse_age("2h") == dt.timedelta(hours=2)
    with pytest.raises(clean_jobs.argparse.ArgumentTypeError):
        clean_jobs.parse_age("soon")


def test_only_old_completed_jobs_are_deleted_across_pages(capsys):
    batch = FakeBatch({"a": [
        job("old-1", done_ago=3 * HOUR), job("old-2", done_ago=2 * HOUR),
        job("young", done_ago=dt.timedelta(minutes=5)),
        job("running", done_ago=None),
        job("kept", done_ago=5 * HOUR, labels={clean_jobs.KEEP_LABEL: "true"}),
    ]})
    rc = clean_jobs.run(batch, FakeCore(["a"]), args(), NOW)
    out = lines(capsys)
    assert rc == 0
    assert batch.deleted == [("a", "old-1"), ("a", "old-2")]
    assert len(batch.list_calls) == 3                       # five Jobs, two per page
    assert out[-1]["too-young"] == 1 and out[-1]["not-complete"] == 1 and out[-1]["keep-label"] == 1


def test_an_active_job_is_never_deleted_however_old(capsys):
    batch = FakeBatch({"a": [job("running", done_ago=None)]})
    clean_jobs.run(batch, FakeCore(["a"]), args("--older-than", "1s"), NOW)
    assert batch.deleted == []


def test_delete_asks_for_background_propagation_and_pins_the_uid():
    batch = FakeBatch({"a": [job("old", done_ago=2 * HOUR, uid="the-uid")]})
    clean_jobs.run(batch, FakeCore(["a"]), args(), NOW)
    _, _, opts = batch.delete_calls[0]
    assert opts.propagation_policy == "Background"
    assert opts.preconditions.uid == "the-uid"


def test_dry_run_is_in_the_delete_body_and_logs_would_delete(capsys):
    # The server reads DeleteOptions from the body alone when there is one, so a
    # dry run sent only as the dry_run query parameter would delete for real.
    batch = FakeBatch({"a": [job("old", done_ago=2 * HOUR)]})
    clean_jobs.run(batch, FakeCore(["a"]), args("--dry-run"), NOW)
    assert batch.deleted == []
    assert batch.delete_calls[0][2].dry_run == ["All"]
    assert lines(capsys)[0]["action"] == "would-delete"


def test_a_refused_namespace_is_logged_and_the_next_one_still_runs(capsys):
    batch = FakeBatch({"b": [job("old", namespace="b", done_ago=2 * HOUR)]}, deny=["a"])
    rc = clean_jobs.run(batch, FakeCore(["a", "b"]), args(), NOW)
    out = lines(capsys)
    assert rc == 1                                           # the exit status says something failed
    assert out[0]["action"] == "refused" and out[0]["namespace"] == "a"
    assert batch.deleted == [("b", "old")]


def test_a_job_that_is_already_gone_or_was_replaced_is_not_an_error(capsys):
    batch = FakeBatch({"a": [job("gone", done_ago=2 * HOUR), job("renamed", done_ago=2 * HOUR)]},
                      errors={("a", "gone"): 404, ("a", "renamed"): 409})
    rc = clean_jobs.run(batch, FakeCore(["a"]), args(), NOW)
    assert rc == 0
    assert [x["action"] for x in lines(capsys)[:2]] == ["gone", "changed"]
