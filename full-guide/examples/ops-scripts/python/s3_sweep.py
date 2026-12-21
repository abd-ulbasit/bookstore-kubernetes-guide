"""Sweep old objects under one prefix of one S3 bucket in two safe steps.

  without --delete   tag each object older than the cutoff sweep=candidate
  with --delete      delete only objects that are older than the cutoff AND already
                     carry that tag, so a person can look at the tagged set first
  --dry-run          do neither: list what the step would touch

  s3_sweep.py BUCKET PREFIX --older-than-days N [--delete] [--dry-run]

One JSON line per action. Lifecycle rules do this job without a script when age
alone decides; use this when a human has to look first.
"""
import argparse
import datetime as dt
import json
import sys

import boto3
from botocore.config import Config

TAG = {"Key": "sweep", "Value": "candidate"}
# Standard mode retries throttling errors such as SlowDown with exponential
# backoff. max_attempts in a Config counts retries, not the first request.
RETRIES = Config(retries={"mode": "standard", "max_attempts": 8})


def log(**fields):
    print(json.dumps(fields, sort_keys=True), flush=True)


def old_objects(s3, bucket, prefix, cutoff, page_size):
    """Yield (key, last_modified) for objects older than cutoff, page by page."""
    pages = s3.get_paginator("list_objects_v2").paginate(
        Bucket=bucket, Prefix=prefix, PaginationConfig={"PageSize": page_size})
    for page in pages:
        for obj in page.get("Contents", []):
            if obj["LastModified"] < cutoff:
                yield obj["Key"], obj["LastModified"]


def tag_set(s3, bucket, key):
    return s3.get_object_tagging(Bucket=bucket, Key=key)["TagSet"]


def is_candidate(s3, bucket, key):
    return TAG in tag_set(s3, bucket, key)


def mark(s3, bucket, key, dry_run):
    # PutObjectTagging sets the whole tag set, so keep the tags the object has.
    if not dry_run:
        tags = [t for t in tag_set(s3, bucket, key) if t["Key"] != TAG["Key"]] + [TAG]
        s3.put_object_tagging(Bucket=bucket, Key=key, Tagging={"TagSet": tags})


def sweep(s3, bucket, prefix, cutoff, delete=False, dry_run=False, page_size=1000, batch=1000):
    counts = {"seen": 0, "skipped": 0, "done": 0, "failed": 0}
    doomed = []
    for key, modified in old_objects(s3, bucket, prefix, cutoff, page_size):
        counts["seen"] += 1
        if delete and not is_candidate(s3, bucket, key):
            counts["skipped"] += 1
            continue
        verb = "delete" if delete else "tag"
        log(action=("would-" if dry_run else "") + verb, bucket=bucket, key=key,
            last_modified=modified.isoformat())
        if delete:
            doomed.append(key)
        else:
            mark(s3, bucket, key, dry_run)
            counts["done"] += 0 if dry_run else 1
    if doomed and not dry_run:
        for i in range(0, len(doomed), batch):
            chunk = doomed[i:i + batch]
            resp = s3.delete_objects(Bucket=bucket, Delete={"Objects": [{"Key": k} for k in chunk], "Quiet": True})
            for err in resp.get("Errors", []):
                log(action="error", key=err["Key"], code=err["Code"])
            counts["failed"] += len(resp.get("Errors", []))
            counts["done"] += len(chunk) - len(resp.get("Errors", []))
    log(action="summary", dry_run=dry_run, delete=delete, **counts)
    return counts


def main(argv=None, s3=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("bucket")
    parser.add_argument("prefix")
    parser.add_argument("--older-than-days", type=float, required=True)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--page-size", type=int, default=1000)
    args = parser.parse_args(argv)
    if not args.prefix:
        parser.error("an empty prefix would sweep the whole bucket")
    if args.older_than_days < 0:
        parser.error("--older-than-days must be 0 or more")
    s3 = s3 or boto3.client("s3", config=RETRIES)
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=args.older_than_days)
    counts = sweep(s3, args.bucket, args.prefix, cutoff, args.delete, args.dry_run, args.page_size)
    return 1 if counts["failed"] else 0


if __name__ == "__main__":
    sys.exit(main())
