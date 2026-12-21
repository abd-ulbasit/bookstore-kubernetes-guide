import datetime as dt
import io

import boto3
import pytest
from botocore.awsrequest import AWSResponse
from moto import mock_aws

import s3_sweep

CREDS = dict(aws_access_key_id="testing", aws_secret_access_key="testing", region_name="eu-west-1")
FUTURE = dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=1)    # everything is older than this
PAST = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=1)      # nothing is


@pytest.fixture
def s3():
    with mock_aws():
        client = boto3.client("s3", config=s3_sweep.RETRIES, **CREDS)
        client.create_bucket(Bucket="lab-bucket", CreateBucketConfiguration={"LocationConstraint": "eu-west-1"})
        for i in range(7):
            client.put_object(Bucket="lab-bucket", Key=f"tmp/{i}", Body=b"x")
        client.put_object(Bucket="lab-bucket", Key="keep/0", Body=b"x")
        yield client


def keys(s3):
    return sorted(o["Key"] for p in s3.get_paginator("list_objects_v2").paginate(Bucket="lab-bucket")
                  for o in p.get("Contents", []))


def test_a_listing_of_seven_objects_takes_three_pages_of_three(s3):
    calls = []
    s3.meta.events.register("after-call.s3.ListObjectsV2", lambda **kw: calls.append(1))
    assert len(list(s3_sweep.old_objects(s3, "lab-bucket", "tmp/", FUTURE, page_size=3))) == 7
    assert len(calls) == 3


def test_nothing_newer_than_the_cutoff_is_touched(s3):
    assert s3_sweep.sweep(s3, "lab-bucket", "tmp/", PAST)["seen"] == 0


def test_dry_run_changes_nothing(s3):
    s3_sweep.sweep(s3, "lab-bucket", "tmp/", FUTURE, dry_run=True)
    s3_sweep.sweep(s3, "lab-bucket", "tmp/", FUTURE, delete=True, dry_run=True)
    assert len(keys(s3)) == 8
    assert s3.get_object_tagging(Bucket="lab-bucket", Key="tmp/0")["TagSet"] == []


def test_delete_removes_only_tagged_objects_under_the_prefix(s3):
    s3_sweep.mark(s3, "lab-bucket", "tmp/0", dry_run=False)
    s3_sweep.mark(s3, "lab-bucket", "tmp/1", dry_run=False)
    counts = s3_sweep.sweep(s3, "lab-bucket", "tmp/", FUTURE, delete=True)
    assert counts["done"] == 2 and counts["skipped"] == 5
    assert keys(s3) == ["keep/0"] + [f"tmp/{i}" for i in range(2, 7)]


def test_marking_keeps_the_tags_an_object_already_has(s3):
    s3.put_object_tagging(Bucket="lab-bucket", Key="tmp/0", Tagging={"TagSet": [{"Key": "team", "Value": "ops"}]})
    s3_sweep.mark(s3, "lab-bucket", "tmp/0", dry_run=False)
    tags = {t["Key"]: t["Value"] for t in s3.get_object_tagging(Bucket="lab-bucket", Key="tmp/0")["TagSet"]}
    assert tags == {"team": "ops", "sweep": "candidate"}


def test_an_empty_prefix_is_refused():
    with pytest.raises(SystemExit):
        s3_sweep.main(["lab-bucket", "", "--older-than-days", "1"], s3=object())


def test_a_negative_age_is_refused():
    with pytest.raises(SystemExit):
        s3_sweep.main(["lab-bucket", "tmp/", "--older-than-days", "-1"], s3=object())


def test_the_client_retries_slowdown_and_gets_the_answer(s3):
    left = [2]

    class Raw(io.BytesIO):
        def stream(self, *a, **k):
            yield self.getvalue()

    def throttle(request, **kw):
        if left[0]:
            left[0] -= 1
            return AWSResponse(request.url, 503, {}, Raw(b"<Error><Code>SlowDown</Code><Message>slow</Message></Error>"))

    s3.meta.events.register_first("before-send.s3.ListObjectsV2", throttle)
    resp = s3.list_objects_v2(Bucket="lab-bucket")
    assert resp["KeyCount"] == 8
    assert resp["ResponseMetadata"]["RetryAttempts"] == 2
