"""shelfctl in Python: the same list, watch and apply as cmd/shelfctl, with the
official client. Usage: shelfctl.py list|watch|apply NAMESPACE ..."""
import sys

from kubernetes import client, config, watch

GROUP, VERSION, PLURAL = "lab.bookstore.example", "v1alpha1", "shelves"


def ready(obj):
    for c in (obj.get("status") or {}).get("conditions") or []:
        if c["type"] == "Ready":
            return c["status"]
    return "(none yet)"


def main():
    cmd, ns = sys.argv[1], sys.argv[2]
    config.load_kube_config()  # inside a Pod: config.load_incluster_config()
    custom = client.CustomObjectsApi()
    core = client.CoreV1Api()
    if cmd == "list":
        for s in custom.list_namespaced_custom_object(GROUP, VERSION, ns, PLURAL)["items"]:
            print(f"shelf {s['metadata']['name']:<10} generation={s['metadata']['generation']} ready={ready(s)}")
        for cm in core.list_namespaced_config_map(ns, label_selector="app.kubernetes.io/managed-by=shelf-controller").items:
            print(f"configmap {cm.metadata.name:<15} data={cm.data}")
    elif cmd == "watch":
        w = watch.Watch()
        for ev in w.stream(custom.list_namespaced_custom_object, GROUP, VERSION, ns, PLURAL,
                           timeout_seconds=int(sys.argv[3])):
            o = ev["object"]
            print(f"{ev['type']:<9} {o['metadata']['name']:<10} rv={o['metadata']['resourceVersion']} ready={ready(o)}")
    elif cmd == "apply":
        name, title, secret = sys.argv[3:6]
        body = {"apiVersion": f"{GROUP}/{VERSION}", "kind": "Shelf",
                "metadata": {"name": name, "namespace": ns},
                "spec": {"title": title, "isbnSecret": secret}}
        # Server-side apply: the apply-patch content type, one field manager,
        # force on conflicts because this tool owns the fields it sends.
        out = custom.patch_namespaced_custom_object(
            GROUP, VERSION, ns, PLURAL, name, body,
            field_manager="shelfctl-py", force=True,
            _content_type="application/apply-patch+yaml")
        print(f"applied shelf/{out['metadata']['name']} generation={out['metadata']['generation']} "
              f"resourceVersion={out['metadata']['resourceVersion']}")


main()
