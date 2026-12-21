"""Apply one ConfigMap key with server-side apply, as the field manager
'ops-script'. Exits 1 on a field conflict unless --force.

  apply_configmap.py NAMESPACE NAME KEY=VALUE [--force] [--dry-run]
"""
import argparse
import sys

from kubernetes import client, config

import kube_ops

MANAGER = "ops-script"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("namespace")
    parser.add_argument("name")
    parser.add_argument("pair", help="KEY=VALUE")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    key, _, value = args.pair.partition("=")
    body = {"apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": args.name, "namespace": args.namespace},
            "data": {key: value}}
    config.load_kube_config()
    core = client.CoreV1Api()
    try:
        out = kube_ops.apply(core.patch_namespaced_config_map, args.name, args.namespace, body,
                             MANAGER, force=args.force, dry_run=args.dry_run)
    except kube_ops.FieldConflict as exc:
        print(f"conflict: {exc}")
        return 1
    print(f"applied {out.metadata.name} resourceVersion={out.metadata.resource_version} data={out.data}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
