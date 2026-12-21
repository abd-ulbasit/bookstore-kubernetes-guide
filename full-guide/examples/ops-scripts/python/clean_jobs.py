"""Delete finished Jobs, and through them their Pods, in the namespaces that
carry a label. One JSON line per action. --dry-run sends every delete as a
server-side dry run: nothing changes, and a missing permission still shows.

  clean_jobs.py --older-than 7d [--dry-run] [--namespace NS ...]
"""
import argparse
import datetime as dt
import json
import re
import sys

from kubernetes import client, config
from kubernetes.client.exceptions import ApiException

import kube_ops

NAMESPACE_LABEL = "ops.bookstore.example/job-cleaner=enabled"
KEEP_LABEL = "ops.bookstore.example/keep"
UNITS = {"s": 1, "m": 60, "h": 3600, "d": 86400}


def parse_age(text):
    match = re.fullmatch(r"(\d+)([smhd])", text)
    if not match:
        raise argparse.ArgumentTypeError(f"not an age like 90s, 15m, 2h or 7d: {text!r}")
    return dt.timedelta(seconds=int(match.group(1)) * UNITS[match.group(2)])


def finished_at(job):
    """When the Job completed, or None while it is running or if it failed."""
    for cond in job.status.conditions or []:
        if cond.type == "Complete" and cond.status == "True":
            return job.status.completion_time
    return None


def decide(job, now, older_than):
    """Return 'delete' or the reason to keep the Job."""
    if (job.metadata.labels or {}).get(KEEP_LABEL) == "true":
        return "keep-label"
    done = finished_at(job)
    if done is None:
        return "not-complete"
    return "delete" if now - done >= older_than else "too-young"


def log(**fields):
    print(json.dumps(fields, sort_keys=True), flush=True)


def namespaces_to_clean(core, args):
    if args.namespace:
        return args.namespace
    return [ns.metadata.name for ns in
            kube_ops.paginate(core.list_namespace, label_selector=NAMESPACE_LABEL, limit=args.page_size)]


def clean_namespace(batch, ns, args, now, counts):
    for job in kube_ops.paginate(batch.list_namespaced_job, ns, limit=args.page_size):
        verdict = decide(job, now, args.older_than)
        if verdict != "delete":
            counts[verdict] = counts.get(verdict, 0) + 1
            continue
        age = int((now - finished_at(job)).total_seconds())
        # Everything the delete needs goes in one DeleteOptions body:
        # - the UID precondition makes the delete apply to this Job only: if the name
        #   was reused since the list, the server answers 409 and deletes nothing;
        # - Background propagation lets the garbage collector delete the Job's Pods
        #   (the API's default for a Job is to orphan them);
        # - dry_run goes in the body too. When a request has a body, the server reads
        #   the options from the body alone and ignores a ?dryRun=All query parameter.
        opts = client.V1DeleteOptions(
            propagation_policy="Background",
            dry_run=["All"] if args.dry_run else None,
            preconditions=client.V1Preconditions(uid=job.metadata.uid))
        try:
            kube_ops.call_with_retry(batch.delete_namespaced_job, job.metadata.name, ns, body=opts)
            action = "would-delete" if args.dry_run else "delete"
        except ApiException as exc:
            if exc.status == 404:
                action = "gone"
            elif exc.status == 409:
                action = "changed"
            else:
                raise
        log(action=action, namespace=ns, job=job.metadata.name, age_seconds=age, dry_run=args.dry_run)
        counts[action] = counts.get(action, 0) + 1


def run(batch, core, args, now):
    counts, failed = {}, False
    try:
        targets = namespaces_to_clean(core, args)
    except ApiException as exc:
        log(action="error", where="list namespaces", status=exc.status, reason=exc.reason)
        return 1
    for ns in targets:
        try:
            clean_namespace(batch, ns, args, now, counts)
        except ApiException as exc:
            # 403 is the Role doing its job; any other status is a real failure. Either
            # way go on to the next namespace, and make the exit status say it happened.
            log(action="refused" if exc.status == 403 else "error", namespace=ns,
                status=exc.status, reason=exc.reason)
            failed = True
    log(action="summary", namespaces=len(targets), dry_run=args.dry_run, **counts)
    return 1 if failed else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--older-than", type=parse_age, required=True)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--namespace", action="append", help="clean this namespace instead of selecting by label")
    parser.add_argument("--page-size", type=int, default=200)
    args = parser.parse_args(argv)
    try:
        config.load_incluster_config()
    except config.ConfigException:
        config.load_kube_config()
    return run(client.BatchV1Api(), client.CoreV1Api(), args, dt.datetime.now(dt.timezone.utc))


if __name__ == "__main__":
    sys.exit(main())
