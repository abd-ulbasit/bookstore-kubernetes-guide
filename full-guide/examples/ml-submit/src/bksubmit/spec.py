"""The short spec a researcher writes, and its checks. Pure: no API calls."""
import re
from dataclasses import dataclass

from kubernetes.utils import parse_quantity

NAME_RE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,40}[a-z0-9])?$")
# An image is accepted only with a digest: a tag can move after the review.
DIGEST_RE = re.compile(r"^[^\s@]+@sha256:[0-9a-f]{64}$")
KNOWN = {"name", "image", "command", "workers", "cpu", "memory", "priority", "checkpoint",
         "maxRestarts", "queue"}


class SpecError(ValueError):
    """The spec cannot be stamped. The message says which field and why."""


@dataclass(frozen=True)
class Spec:
    name: str
    image: str
    command: list[str]
    workers: int
    cpu: str
    memory: str
    priority: str
    checkpoint: str | None = None
    max_restarts: int = 2
    queue: str | None = None

    def per_worker(self):
        """Requests of one worker as Decimals, by resource name."""
        return {"cpu": parse_quantity(self.cpu), "memory": parse_quantity(self.memory)}

    def total(self):
        """Requests of the whole gang: Kueue admits all workers or none."""
        return {k: v * self.workers for k, v in self.per_worker().items()}


def parse(doc):
    """Check a loaded YAML document and return a Spec, or raise SpecError."""
    if not isinstance(doc, dict):
        raise SpecError("the spec must be a mapping")
    unknown = sorted(set(doc) - KNOWN)
    if unknown:
        raise SpecError(f"unknown field(s): {', '.join(unknown)}")
    for key in ("name", "image", "command", "workers", "cpu", "memory", "priority"):
        if key not in doc:
            raise SpecError(f"missing field: {key}")
    if not isinstance(doc["name"], str) or not NAME_RE.match(doc["name"]):
        raise SpecError("name: lower case letters, digits and '-', at most 42 characters")
    if not isinstance(doc["image"], str) or not DIGEST_RE.match(doc["image"]):
        raise SpecError("image: pin it by digest (name@sha256:<64 hex>); a tag can move")
    cmd = doc["command"]
    if not isinstance(cmd, list) or not cmd or not all(isinstance(c, str) for c in cmd):
        raise SpecError("command: a non-empty list of strings")
    workers = doc["workers"]
    if isinstance(workers, bool) or not isinstance(workers, int) or not 1 <= workers <= 64:
        raise SpecError("workers: an integer from 1 to 64")
    for key in ("cpu", "memory"):
        try:
            if parse_quantity(str(doc[key])) <= 0:
                raise ValueError
        except (ValueError, ArithmeticError):
            raise SpecError(f"{key}: a positive Kubernetes quantity such as 250m or 64Mi") from None
    restarts = doc.get("maxRestarts", 2)
    if isinstance(restarts, bool) or not isinstance(restarts, int) or not 0 <= restarts <= 10:
        raise SpecError("maxRestarts: an integer from 0 to 10")
    return Spec(name=doc["name"], image=doc["image"], command=list(cmd), workers=workers,
                cpu=str(doc["cpu"]), memory=str(doc["memory"]), priority=str(doc["priority"]),
                checkpoint=doc.get("checkpoint"), max_restarts=restarts, queue=doc.get("queue"))
