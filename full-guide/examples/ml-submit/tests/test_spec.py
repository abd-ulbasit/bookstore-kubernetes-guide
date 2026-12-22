import pytest

from bksubmit import spec
from conftest import DIGEST, doc


def test_a_valid_spec_parses_and_totals_the_gang():
    s = spec.parse(doc(workers=4, cpu="250m", memory="64Mi"))
    assert s.name == "tune-1" and s.image == DIGEST and s.max_restarts == 2
    total = s.total()
    assert total["cpu"] == 1 and total["memory"] == 4 * 64 * 2**20


@pytest.mark.parametrize("image", ["busybox:1.36", "busybox", "busybox@sha256:abc",
                                   "busybox:1.36@sha256:" + "ab" * 32 + "x"])
def test_an_image_without_a_full_digest_is_refused(image):
    with pytest.raises(spec.SpecError, match="digest"):
        spec.parse(doc(image=image))


def test_a_digest_with_a_tag_in_front_is_accepted():
    assert spec.parse(doc(image="busybox:1.36@sha256:" + "ab" * 32)).image.endswith("ab" * 32)


@pytest.mark.parametrize("bad, text", [
    ({"workers": 0}, "workers"), ({"workers": 65}, "workers"), ({"workers": True}, "workers"),
    ({"workers": "2"}, "workers"), ({"cpu": "lots"}, "cpu"), ({"memory": "-1Gi"}, "memory"),
    ({"name": "Tune_1"}, "name"), ({"name": "x" * 60}, "name"), ({"command": []}, "command"),
    ({"command": "sh -c true"}, "command"), ({"maxRestarts": 11}, "maxRestarts"),
    ({"gpus": 1}, "unknown field"),
])
def test_bad_fields_are_refused_with_the_field_named(bad, text):
    with pytest.raises(spec.SpecError, match=text):
        spec.parse(doc(**bad))


def test_a_missing_field_is_named():
    d = doc()
    del d["priority"]
    with pytest.raises(spec.SpecError, match="missing field: priority"):
        spec.parse(d)


def test_the_spec_must_be_a_mapping():
    with pytest.raises(spec.SpecError, match="mapping"):
        spec.parse(["name"])
