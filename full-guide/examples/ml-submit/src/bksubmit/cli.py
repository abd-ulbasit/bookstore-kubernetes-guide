"""The two commands: `submit SPEC` and `why [NAME]`. Exit codes: 0 done, 1 an API error,
2 refused before anything was sent (a bad spec, no queue, over quota), 3 a field conflict."""
import argparse
import json
import sys

import yaml
from kubernetes import client, config
from kubernetes.client.exceptions import ApiException

import kube_ops
from bksubmit import quota, spec as specmod, stamp, why as whymod
from bksubmit.kueue import UNREADABLE, Kueue

MANAGER = "bksubmit"


def pick_queue(kueue, namespace, wanted):
    """The LocalQueue to use: the one named, else the namespace's only one."""
    queues = kueue.local_queues(namespace)
    names = sorted(q["metadata"]["name"] for q in queues)
    if wanted:
        if wanted not in names:
            raise specmod.SpecError(f"queue: no LocalQueue {wanted} in {namespace} (found: "
                                    f"{', '.join(names) or 'none'})")
        return next(q for q in queues if q["metadata"]["name"] == wanted)
    if len(names) != 1:
        raise specmod.SpecError(f"queue: {namespace} has {len(names)} LocalQueues "
                                f"({', '.join(names) or 'none'}); name one in the spec")
    return queues[0]


def run_submit(kueue, patch_jobset, doc, namespace, out, dry_run=False, allow_over_quota=False,
               retry=None):
    """Check, stamp and apply. `patch_jobset(name, namespace, body, **kw)` is a typed patch call.
    `retry` is passed to kube_ops.apply (a test injects sleep and jitter)."""
    try:
        spec = specmod.parse(doc)
        lq = pick_queue(kueue, namespace, spec.queue)
        cq_name = lq["spec"]["clusterQueue"]
        wpc = kueue.priority_class(spec.priority)
        if wpc is None:
            raise specmod.SpecError(f"priority: no WorkloadPriorityClass {spec.priority}")
        cq = kueue.cluster_queue(cq_name)
    except specmod.SpecError as exc:
        print(f"refused: {exc}", file=out)
        return 2
    total = spec.total()
    asks = ", ".join(f"{k} {quota.fmt(k, v)}" for k, v in total.items())
    print(f"queue {lq['metadata']['name']} -> {cq_name}; priority {spec.priority} "
          f"({wpc['value']}); {spec.workers} workers; the gang asks {asks}", file=out)
    if cq is UNREADABLE:
        print(f"quota check skipped: this identity cannot read the ClusterQueue {cq_name}",
              file=out)
    elif cq is None:
        print(f"quota check skipped: the LocalQueue points at ClusterQueue {cq_name}, which "
              "does not exist", file=out)
    else:
        ok, lines = quota.check(total, cq)
        for line in lines:
            print(f"quota check: {line}", file=out)
        if not ok and not allow_over_quota:
            print("refused: the gang can never fit this queue (--allow-over-quota sends it "
                  "anyway; Kueue then holds it pending)", file=out)
            return 2
    body = stamp.stamp_jobset(spec, namespace, lq["metadata"]["name"])
    before = kueue.jobset(namespace, spec.name)
    try:
        result = kube_ops.apply(patch_jobset, spec.name, namespace, body, MANAGER, dry_run=dry_run,
                                **(retry or {}))
    except kube_ops.FieldConflict as exc:
        print(f"conflict: another manager owns {exc}; nothing was changed", file=out)
        return 3
    if dry_run:
        print(f"dry run: the API server accepted jobset/{spec.name} and stored nothing", file=out)
        print(yaml.safe_dump(body, sort_keys=False), file=out, end="")
        return 0
    # A create answers 201, and client 37.0.3 deserializes only the 200 of a custom-object
    # patch, so the call returns None. Read the object back for its resourceVersion.
    result = result or kueue.jobset(namespace, spec.name)
    rv = result["metadata"]["resourceVersion"]
    state = "created" if before is None else (
        "unchanged" if before["metadata"]["resourceVersion"] == rv else "updated")
    print(f"jobset/{spec.name} {state} in {namespace} (field manager {MANAGER})", file=out)
    if spec.checkpoint:
        print(f"checkpoint claim {spec.checkpoint} at {stamp.CKPT_MOUNT}; "
              f"CKPT_DIR={stamp.CKPT_MOUNT}/{spec.name}", file=out)
    print(f"next: why {spec.name}", file=out)
    return 0


def run_why(kueue, namespace, name, out):
    if name is None:
        rows = []
        for wl in kueue.workloads(namespace):
            v = whymod.explain(wl)
            owner = next((o["name"] for o in wl["metadata"].get("ownerReferences", [])), "-")
            rows.append((owner, v.state, v.reason))
        print(f"{'JOBSET':<28}{'STATE':<12}REASON", file=out)
        for owner, state, reason in sorted(rows):
            print(f"{owner:<28}{state:<12}{reason}", file=out)
        print(f"{len(rows)} workloads, read in {kueue.list_calls} list call(s) of at most "
              f"{kueue.page_size}", file=out)
        return 0
    js = kueue.jobset(namespace, name)
    if js is None:
        print(f"no JobSet {name} in {namespace}", file=out)
        return 2
    wl = kueue.workload_of(js)
    cq = lq = known = None
    if wl is not None:
        lqs = {q["metadata"]["name"]: q for q in kueue.local_queues(namespace)}
        lq = lqs.get(wl["spec"].get("queueName"))
        if lq is not None:
            # A ClusterQueue this identity cannot read (or that is gone) only costs the queue lines.
            cq = kueue.cluster_queue(lq["spec"]["clusterQueue"]) or None
        if any(c["type"] == "Preempted" and c["status"] == "True"
               for c in (wl.get("status") or {}).get("conditions", [])):
            known = {w["metadata"]["uid"]: w for w in kueue.workloads(namespace)}
    verdict = whymod.explain(wl, cq=cq, lq=lq, jobset=js, known=known)
    for line in whymod.render(verdict, jobset=js, wl=wl):
        print(line, file=out)
    return 0


def main(argv=None, out=None, kueue=None, patch_jobset=None):
    out = out or sys.stdout
    ap = argparse.ArgumentParser(prog="bksubmit")
    ap.add_argument("-n", "--namespace")
    # The same option after the subcommand; SUPPRESS keeps it from resetting a value given before.
    ns_opt = argparse.ArgumentParser(add_help=False)
    ns_opt.add_argument("-n", "--namespace", default=argparse.SUPPRESS)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("submit", parents=[ns_opt],
                       help="stamp and apply a queued JobSet from a short spec")
    s.add_argument("spec")
    s.add_argument("--dry-run", action="store_true", help="server-side dry run")
    s.add_argument("--allow-over-quota", action="store_true")
    w = sub.add_parser("why", parents=[ns_opt], help="say why a job is pending, running or gone")
    w.add_argument("name", nargs="?")
    w.add_argument("--page-size", type=int, default=100)
    args = ap.parse_args(argv)
    namespace = args.namespace
    if kueue is None:
        config.load_kube_config()
        namespace = namespace or config.list_kube_config_contexts()[1]["context"].get("namespace")
        co = client.CustomObjectsApi()
        kueue = Kueue(co, page_size=getattr(args, "page_size", 100))
        patch_jobset = _patch_jobset(co)
    if not namespace:
        print("refused: no namespace (use -n, or set one in the kubeconfig context)", file=out)
        return 2
    try:
        if args.cmd == "submit":
            with open(args.spec, encoding="utf-8") as fh:
                doc = yaml.safe_load(fh)
            return run_submit(kueue, patch_jobset, doc, namespace, out, args.dry_run,
                              args.allow_over_quota)
        return run_why(kueue, namespace, args.name, out)
    except ApiException as exc:
        try:
            detail = json.loads(exc.body)["message"]
        except (TypeError, ValueError, KeyError):
            detail = exc.reason
        print(f"API error {exc.status}: {detail}", file=out)
        return 1


def _patch_jobset(co):
    g, v, p = stamp.GROUP, stamp.VERSION, stamp.PLURAL

    def patch(name, namespace, body, **kw):
        return co.patch_namespaced_custom_object(g, v, namespace, p, name, body, **kw)
    return patch
