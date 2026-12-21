"""The lab's driver for s3_sweep.py: moto serves S3 inside this process, so there
is no account, no network and no credentials of value. Run once per mode."""
import contextlib
import io
import sys

import boto3
from botocore.awsrequest import AWSResponse
from moto import mock_aws

import s3_sweep

# moto accepts any credentials; these are placeholders and never leave the process.
SESSION = dict(aws_access_key_id="testing", aws_secret_access_key="testing", region_name="eu-west-1")


def seed(s3, bucket):
    s3.create_bucket(Bucket=bucket, CreateBucketConfiguration={"LocationConstraint": "eu-west-1"})
    for i in range(6):
        s3.put_object(Bucket=bucket, Key=f"tmp/report-{i:02d}.csv", Body=b"x")
    for i in range(2):
        s3.put_object(Bucket=bucket, Key=f"keep/report-{i:02d}.csv", Body=b"x")


def keys(s3, bucket):
    pages = s3.get_paginator("list_objects_v2").paginate(Bucket=bucket)
    return sorted(o["Key"] for p in pages for o in p.get("Contents", []))


def throttle_first(s3, times):
    """Answer the first `times` ListObjectsV2 calls with S3's 503 SlowDown."""
    left = [times]

    class Raw(io.BytesIO):
        def stream(self, *args, **kwargs):
            yield self.getvalue()

    def handler(request, **kwargs):
        if left[0] > 0:
            left[0] -= 1
            body = (b'<?xml version="1.0"?><Error><Code>SlowDown</Code>'
                    b'<Message>Please reduce your request rate.</Message></Error>')
            return AWSResponse(request.url, 503, {}, Raw(body))
        return None

    s3.meta.events.register_first("before-send.s3.ListObjectsV2", handler)


def main():
    bucket, tmp_prefix = "lab-sweep", "tmp/"
    # A cutoff of now makes every object "old": moto stamps objects when they are seeded.
    old = ["--older-than-days", "0"]
    with mock_aws():
        s3 = boto3.client("s3", config=s3_sweep.RETRIES, **SESSION)
        seed(s3, bucket)
        calls = []
        s3.meta.events.register("after-call.s3.ListObjectsV2", lambda **kw: calls.append(1))
        steps = [
            ("dry run of the tag step", [bucket, tmp_prefix, *old, "--page-size", "4", "--dry-run"], True),
            ("tag step", [bucket, tmp_prefix, *old, "--page-size", "4"], False),
            ("dry run of the delete step", [bucket, tmp_prefix, *old, "--delete", "--dry-run"], False),
            ("delete step", [bucket, tmp_prefix, *old, "--delete"], False),
        ]
        for title, argv, full in steps:
            print(f"## {title}")
            before = len(calls)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = s3_sweep.main(argv, s3=s3)
            lines = out.getvalue().splitlines()
            shown = lines if full else [lines[0], f"... {len(lines) - 2} more action lines", lines[-1]]
            print("\n".join(shown))
            print(f"exit={rc} list calls={len(calls) - before} objects now: {len(keys(s3, bucket))}")
        print("## what is left:", keys(s3, bucket)[:3], "...")
        print("## a throttled list: two SlowDown answers, then the real one")
        throttle_first(s3, 2)
        resp = s3.list_objects_v2(Bucket=bucket)
        print("keys:", resp["KeyCount"], "retry attempts:", resp["ResponseMetadata"]["RetryAttempts"])
        print("## moto is not AWS: DescribeVolumes with MaxResults=3")
        ec2 = boto3.client("ec2", **SESSION)
        for _ in range(7):
            ec2.create_volume(AvailabilityZone="eu-west-1a", Size=1)
        page = ec2.describe_volumes(MaxResults=3)
        print("volumes in the first page:", len(page["Volumes"]), "NextToken:", page.get("NextToken"))


if __name__ == "__main__":
    sys.exit(main())
