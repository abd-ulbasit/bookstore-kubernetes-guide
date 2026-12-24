#!/usr/bin/env python3
"""Tests for the registry half of G5 (`registry_gate.py`).

Run from the repository root:

    python -m unittest discover -s .github/scripts/gates

The gate has two registries and checks each in both directions. Namespaces
above `restricted` live in `security/namespace-exceptions.yaml`; scanner
exceptions live in `.trivyignore.yaml`. Temporary trees only.
"""

from __future__ import annotations

import contextlib
import io
import json
import tempfile
import textwrap
import unittest
from collections import Counter
from datetime import date, timedelta
from pathlib import Path
from unittest import mock

import yaml

import registry_gate as rg
import scanner_registry as sr
from test_gates import HARDENED, HAVE_TRIVY, fenced, fixture, write
from test_also_trees import HAVE_HELM, HAVE_KUBECTL, make_chart
from test_scanner_registry import entry, registry_text

TODAY = date.today()
CITATION = "https://kubernetes.io/docs/concepts/security/pod-security-standards/"


def namespace_doc(name: str, **labels: str) -> str:
    lines = ["apiVersion: v1", "kind: Namespace", "metadata:", f"  name: {name}", "  labels:"]
    lines += [f"    pod-security.kubernetes.io/{mode}: {level}" for mode, level in labels.items()]
    return "\n".join(lines) + "\n"


def ns_entry(namespace="psa-lab", level="privileged", **over) -> dict:
    body = {
        "namespace": namespace, "level": level,
        "reason": "the lab shows what the privileged profile allows",
        "upstream": CITATION, "chapter": "01-core/01-a.md",
        "expires": TODAY + timedelta(days=200),
    }  # fmt: skip
    body.update(over)
    return {k: v for k, v in body.items() if v is not None}


def ns_registry_text(*entries: dict) -> str:
    return yaml.safe_dump({"exceptions": list(entries)}, sort_keys=False)


LAB_CHAPTER = (
    "# Lab\n\nThe namespace is labelled `pod-security.kubernetes.io/enforce=privileged` here.\n\n"
    + fenced("kubectl create ns psa-lab\nkubectl label ns psa-lab pod-security.kubernetes.io/enforce=privileged\n", "bash")
    + "\n"
    + fenced(namespace_doc("bookstore", enforce="restricted", warn="restricted"))
)


class LabelReaderTests(unittest.TestCase):
    def uses(self, uses):
        return {(u.namespace, u.mode, u.level) for u in uses}

    def test_namespace_documents_give_one_use_per_mode_and_ignore_versions(self):
        text = namespace_doc("tools", enforce="privileged", warn="baseline", **{"enforce-version": "latest"})
        text += "    team: platform\n"
        uses = rg.labels_in_documents(list(yaml.safe_load_all(text)), "x.yaml")
        self.assertEqual(self.uses(uses), {("tools", "enforce", "privileged"), ("tools", "warn", "baseline")})
        self.assertEqual({u.where for u in uses}, {"x.yaml"})

    def test_a_namespace_nested_in_another_object_is_found(self):
        doc = {
            "kind": "Composition",
            "spec": {"resources": [{"base": {"spec": {"manifest": yaml.safe_load(namespace_doc("tenant", audit="baseline"))}}}]},
        }  # fmt: skip
        self.assertEqual(self.uses(rg.labels_in_documents([doc], "c")), {("tenant", "audit", "baseline")})

    def test_the_same_labels_on_another_kind_are_not_a_namespace(self):
        text = namespace_doc("x", enforce="privileged").replace("kind: Namespace", "kind: Deployment")
        self.assertEqual(rg.labels_in_documents(list(yaml.safe_load_all(text)), "d"), [])

    def test_shell_forms(self):
        key = "pod-security.kubernetes.io"
        cases = {
            f"kubectl label ns psa-lab {key}/enforce=privileged": {("psa-lab", "enforce", "privileged")},
            f"kubectl label namespace x {key}/enforce=baseline --overwrite": {("x", "enforce", "baseline")},
            f"kubectl label --overwrite ns/runtime-test {key}/enforce=baseline": {("runtime-test", "enforce", "baseline")},
            f"kubectl --context kind-lab label ns x {key}/audit=privileged": {("x", "audit", "privileged")},
            f"$ kubectl label ns x {key}/warn=baseline": {("x", "warn", "baseline")},
            f"kubectl label ns x \\\n  {key}/enforce=baseline \\\n  {key}/warn=baseline --overwrite":
                {("x", "enforce", "baseline"), ("x", "warn", "baseline")},
            f"kubectl label ns x {key}/enforce=restricted": {("x", "enforce", "restricted")},
            f'kubectl label ns "$NS" {key}/enforce=privileged': {("$NS", "enforce", "privileged")},
            f"kubectl label ns x {key}/enforce-": set(),
            f"kubectl label ns x {key}/enforce-version=latest": set(),
            f"kubectl label pod web {key}/enforce=privileged": set(),
            "kubectl label ns x team=platform": set(),
            f"# kubectl label ns x {key}/enforce=privileged": set(),
        }  # fmt: skip
        for text, want in cases.items():
            with self.subTest(text):
                self.assertEqual(self.uses(rg.labels_in_shell(text + "\n", "s")), want)

    def test_every_namespace_a_label_command_names_is_credited(self):
        key = "pod-security.kubernetes.io"
        priv = f"{key}/enforce=privileged"
        cases = {
            f"kubectl label ns a b {priv}": {"a", "b"},
            f"kubectl label namespaces a b c {priv} --overwrite": {"a", "b", "c"},
            f"kubectl label namespace a {priv} b": {"a", "b"},
            f"kubectl label ns --context kind-x a b {priv}": {"a", "b"},
            f"kubectl label ns a --overwrite b -o name c {priv}": {"a", "b", "c"},
            f"kubectl label --overwrite ns/a namespace/b namespaces/c {priv}": {"a", "b", "c"},
            f"kubectl label ns a b \\\n  {priv} 2>&1 >/dev/null": {"a", "b"},
            f"kubectl -n default label ns a b {priv}": {"a", "b"},
            f"kubectl label ns a \\\\\n  b {priv}": {"a", "b"},
            f"kubectl label ns <NS> {priv}": {"<NS>"},
        }  # fmt: skip
        for text, want in cases.items():
            with self.subTest(text):
                self.assertEqual(self.uses(rg.labels_in_shell(text + "\n", "s")), {(n, "enforce", "privileged") for n in want})

    def test_each_command_on_a_line_is_read_apart(self):
        key = "pod-security.kubernetes.io"
        text = f"kubectl label ns a {key}/enforce=restricted && kubectl label ns b {key}/enforce=privileged; echo done\n"
        self.assertEqual(self.uses(rg.labels_in_shell(text, "s")), {("a", "enforce", "restricted"), ("b", "enforce", "privileged")})
        one_line = f'mk() {{ kubectl label ns "$1" {key}/enforce=privileged; }}\n'
        self.assertEqual(self.uses(rg.labels_in_shell(one_line, "s")), {("$1", "enforce", "privileged")})

    def test_a_label_on_namespaces_it_cannot_name_credits_none(self):
        key = "pod-security.kubernetes.io"
        for text in (
            f"kubectl label ns -l team=x {key}/enforce=privileged",
            f"kubectl label ns --selector team {key}/enforce=privileged",
            f"kubectl label ns --all {key}/enforce=privileged",
            f"kubectl label -f ns.yaml {key}/enforce=privileged",
            f"kubectl label ns {key}/enforce=privileged",
        ):
            with self.subTest(text):
                self.assertEqual(rg.labels_in_shell(text + "\n", "s"), [])

    def test_terraform_labels_take_the_nearest_name_above_them(self):
        text = textwrap.dedent(
            """\
            resource "kubernetes_namespace" "falco" {
              metadata {
                name = "falco"
                labels = {
                  "pod-security.kubernetes.io/enforce"         = "privileged"
                  "pod-security.kubernetes.io/enforce-version" = "latest"
                  "pod-security.kubernetes.io/warn"            = "baseline"
                }
              }
            }
            resource "kubernetes_namespace" "other" {
              metadata {
                name = "other"
                labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
              }
            }
            """
        )
        self.assertEqual(
            self.uses(rg.labels_in_terraform(text, "falco.tf")),
            {("falco", "enforce", "privileged"), ("falco", "warn", "baseline"), ("other", "enforce", "restricted")},
        )
        self.assertEqual(rg.labels_in_terraform('"pod-security.kubernetes.io/enforce" = "privileged"\n', "t.tf"), [])

    def test_hits_count_every_literal_label_above_restricted_and_skip_comments(self):
        text = textwrap.dedent(
            """\
            pod-security.kubernetes.io/enforce: privileged
            # pod-security.kubernetes.io/enforce: baseline
            kubectl label ns a pod-security.kubernetes.io/warn=baseline
            "pod-security.kubernetes.io/audit" = "privileged"
            ns.Labels["pod-security.kubernetes.io/enforce"] = "privileged"
            pod-security.kubernetes.io/enforce-version: privileged
            pod-security.kubernetes.io/enforce: restricted
            pod-security.kubernetes.io/warn: {managed: baseline}
            pod-security.kubernetes.io/audit: {managed: restricted}
            """
        )
        self.assertEqual(
            rg.hits_above_restricted(text),
            Counter({("enforce", "privileged"): 2, ("warn", "baseline"): 2, ("audit", "privileged"): 1}),
        )

    def test_a_terraform_name_the_gate_cannot_read_is_not_credited_to_the_namespace_above(self):
        text = textwrap.dedent(
            """\
            resource "kubernetes_namespace" "a" {
              metadata {
                name   = "a"
                labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
              }
            }
            resource "kubernetes_namespace" "b" {
              metadata {
                name   = var.name
                labels = { "pod-security.kubernetes.io/enforce" = "privileged" }
              }
            }
            """
        )
        self.assertEqual(
            self.uses(rg.labels_in_terraform(text, "t.tf")),
            {("a", "enforce", "restricted"), ("var.name", "enforce", "privileged")},
        )


class TreeScanTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.root = self.tmp / "guide"
        self.work = self.tmp / "work"
        self.work.mkdir()
        self.key = "pod-security.kubernetes.io"

    def scan(self, **kwargs):
        return rg.scan_labels(self.root, self.work, **kwargs)

    def found(self, scan):
        return {(u.namespace, u.mode, u.level) for u in scan.uses}

    def test_every_place_a_label_is_written_is_read(self):
        write(self.root, "01-core/01-a.md", LAB_CHAPTER)
        write(self.root, "examples/ns.yaml", namespace_doc("tools", enforce="baseline"))
        write(self.root, "examples/lab.sh", f"kubectl label ns shell-lab {self.key}/enforce=privileged\n")
        write(self.root, "examples/evidence.txt", f"$ kubectl label ns shell-lab {self.key}/enforce=privileged\nnamespace/shell-lab labeled\n")
        write(
            self.root, "examples/falco.tf",
            f'resource "kubernetes_namespace" "falco" {{\n  metadata {{\n    name = "falco"\n    labels = {{\n      "{self.key}/enforce" = "privileged"\n    }}\n  }}\n}}\n',
        )  # fmt: skip
        write(
            self.root, "01-core/02-b.md",
            "# B\n\n" + fenced(f"kubectl apply -f - <<EOF\n{namespace_doc('heredoc-ns', enforce='baseline')}EOF\n", "bash"),
        )
        scan = self.scan()
        self.assertEqual(scan.unattached, [])
        self.assertEqual(
            self.found(scan),
            {
                ("psa-lab", "enforce", "privileged"), ("bookstore", "enforce", "restricted"), ("bookstore", "warn", "restricted"),
                ("tools", "enforce", "baseline"), ("shell-lab", "enforce", "privileged"), ("falco", "enforce", "privileged"),
                ("heredoc-ns", "enforce", "baseline"),
            },
        )  # fmt: skip

    def test_prose_outside_a_fence_is_not_a_label(self):
        write(self.root, "01-core/01-a.md", LAB_CHAPTER)
        self.assertEqual(self.scan().unattached, [])

    def test_captured_output_is_not_a_label_anyone_writes(self):
        shown = namespace_doc("shown", enforce="privileged")
        write(self.root, "01-core/01-a.md", "# A\n\n<!-- gate: output -->\n\n" + fenced(shown))
        write(self.root, "examples/ns.yaml", namespace_doc("bookstore", enforce="restricted"))
        scan = self.scan()
        self.assertEqual((scan.unattached, {u.namespace for u in scan.uses}), ([], {"bookstore"}))

    def test_part_18_is_read(self):
        cmd = f"kubectl label ns shown {self.key}/enforce=privileged\n"
        write(self.root, "18-devsecops-practice/x.md", fenced(cmd, "bash"))
        write(self.root, "examples/ns.yaml", namespace_doc("bookstore", enforce="restricted"))
        self.assertIn("shown", {u.namespace for u in self.scan().uses})

    @unittest.skipUnless(HAVE_HELM, "helm is not on PATH")
    def test_raw_chart_templates_are_not_read(self):
        # The raw template mentions `privileged`, but the rendered chart never sets it.
        template = (
            "apiVersion: v1\nkind: Namespace\nmetadata:\n  name: {{ .Release.Name }}\n  labels:\n"
            f"    {self.key}/enforce: restricted\n"
            f"{{{{- if .Values.never }}}}\n    {self.key}/warn: privileged\n{{{{- end }}}}\n"
        )
        make_chart(self.root / "examples", rel="helm/c", template=template)
        write(self.root / "examples/helm/c", "values.yaml", "never: false\n")
        scan = self.scan()
        self.assertEqual(scan.unattached, [])
        self.assertEqual({u.level for u in scan.uses}, {"restricted"})

    def test_a_label_no_reader_can_attach_to_a_namespace_is_named(self):
        write(self.root, "examples/ctrl.go", f'ns.Labels["{self.key}/enforce"] = "privileged"\n')
        write(self.root, "examples/ns.yaml", namespace_doc("bookstore", enforce="restricted"))
        (message,) = self.scan().unattached
        self.assertIn("ctrl.go", message)
        self.assertIn("enforce=privileged", message)

    def test_a_manifest_that_does_not_parse_cannot_hide_its_label(self):
        write(self.root, "examples/broken.yaml", f"kind: Namespace\nmetadata: [unclosed\n  labels:\n    {self.key}/enforce: privileged\n")
        (message,) = self.scan().unattached
        self.assertIn("broken.yaml", message)

    @unittest.skipUnless(HAVE_HELM, "helm is not on PATH")
    def test_a_chart_is_read_rendered_with_each_values_file(self):
        template = f"apiVersion: v1\nkind: Namespace\nmetadata:\n  name: web\n  labels:\n    {self.key}/enforce: {{{{ .Values.level }}}}\n"
        make_chart(self.root / "examples", template=template, **{"values-priv.yaml": "level: privileged\n"})
        write(self.root / "examples/helm/web", "values.yaml", "level: restricted\n")
        scan = self.scan()
        by_where = {u.where: u.level for u in scan.uses}
        self.assertEqual(
            sorted(by_where.values()), ["privileged", "restricted"], by_where
        )
        self.assertTrue(any("values-priv.yaml" in where for where in by_where), by_where)
        self.assertEqual((scan.unattached, scan.nonliteral), ([], []))

    def test_a_heredoc_after_a_here_string_is_read(self):
        # A here-string once opened a heredoc that ran to the end of the file,
        # so the Namespace below was read as shell, its label unattached.
        doc = namespace_doc("lab-a", enforce="privileged", audit="restricted")
        write(self.root, "examples/lab.sh", 'v=$(jq -r .x <<<"$json")\nkubectl apply -f - <<EOF\n' + doc + "EOF\n")
        scan = self.scan()
        self.assertEqual(scan.unattached, [])
        self.assertEqual(self.found(scan), {("lab-a", "enforce", "privileged"), ("lab-a", "audit", "restricted")})

    def test_a_label_on_several_namespaces_credits_each(self):
        write(self.root, "examples/lab.sh", f"kubectl label ns a b c {self.key}/enforce=privileged\n")
        scan = self.scan()
        self.assertEqual(scan.unattached, [])
        self.assertEqual(self.found(scan), {(n, "enforce", "privileged") for n in "abc"})

    def test_a_label_it_cannot_attach_is_reported_beside_one_on_several_namespaces(self):
        for unread in ("-l team=x", "--all", "-f ns.yaml", "pod web"):
            with self.subTest(unread):
                target = unread if unread.startswith("pod") else f"ns {unread}" if not unread.startswith("-f") else unread
                write(
                    self.root, "examples/lab.sh",
                    f"kubectl label ns a b c {self.key}/enforce=privileged\n"
                    f"kubectl label {target} {self.key}/enforce=privileged\n",
                )  # fmt: skip
                scan = self.scan()
                self.assertEqual(len(scan.unattached), 1, scan.unattached)
                self.assertIn("1 label(s) above restricted (enforce=privileged)", scan.unattached[0])


KEY = "pod-security.kubernetes.io"
ORIGINAL_FIND_OVERLAYS = rg.gr.find_overlays

# A helper whose level is a parameter, as labs/08-06.sh writes it.
NS_HELPER = f"""ns() {{
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    {KEY}/enforce: $2
    {KEY}/audit: restricted
YAML
}}
"""


class LiteralSiteTests(unittest.TestCase):
    """Which lines hold a key, a level or a name the gate cannot read as a literal."""

    def sites(self, text, language="shell"):
        lines = text.split("\n")
        shell = rg.ShellText(lines, shell=language == "shell")
        return [(s.kind, s.value) for s in rg._find_sites(lines, language, shell)]

    def test_each_level_that_is_not_a_literal_is_a_site(self):
        cases = {
            f"kubectl label ns x {KEY}/enforce=$LEVEL": "$LEVEL",
            f'kubectl label ns x "{KEY}/enforce=${{L}}"': "${L}",
            f"kubectl label --overwrite ns <NS> {KEY}/enforce=<OLD-LEVEL>": "<OLD-LEVEL>",
            f"    {KEY}/enforce: $2": "$2",
            f'    {KEY}/warn: "{{{{ .Values.level }}}}"': "{{",
            f'      "{KEY}/enforce" = var.level': "var.level",
            f"    {KEY}/audit: {{managed: $L}}": "{managed:",
            f'ns.Labels["{KEY}/enforce"] = level': "level",
            f'.metadata.labels["{KEY}/enforce"] |= $l': "$l",
            f"    {KEY}/enforce:": "",
        }  # fmt: skip
        for line, value in cases.items():
            with self.subTest(line):
                self.assertEqual(self.sites(line), [("level", value)])

    def test_a_key_built_from_or_passed_through_a_variable_is_a_site(self):
        for line in (
            f"kubectl label ns x {KEY}/$mode=privileged",
            f'kubectl label ns x "{KEY}/${{m}}=privileged"',
            f'key := "{KEY}/" + mode',
            f'jq -nc --arg k "{KEY}/enforce" --arg l "$2" \'{{metadata: {{labels: {{($k): $l}}}}}}\'',
            f"K={KEY}/enforce",
            f'local key="{KEY}/warn"',
        ):
            with self.subTest(line):
                self.assertEqual([kind for kind, _ in self.sites(line)], ["key"])

    def test_literals_reads_and_versions_are_not_sites(self):
        for line in (
            f"kubectl label ns x {KEY}/enforce=privileged {KEY}/warn=restricted --overwrite",
            f'    "{KEY}/enforce": "baseline",',
            f"    {KEY}/enforce: {{managed: restricted}}",
            f"    {KEY}/enforce-version: $PSA_V",
            f"kubectl label ns x {KEY}/enforce-",
            f"kubectl get ns -L {KEY}/enforce,{KEY}/warn",
            f"object.metadata.labels['{KEY}/enforce'] : ''",
            f"oldObject.metadata.?labels['{KEY}/enforce'].orValue('') == 'privileged'",
            f"kubectl get ns -l {KEY}/enforce!=restricted",
            f'  - "namespaces=[{KEY}/enforce]"',
            f"  - key: {KEY}/enforce",
            f"# kubectl label ns x {KEY}/enforce=$LEVEL",
            f"label_of p08-04-solar-dev {KEY}/enforce",
            f"see {KEY}/ for the keys",
        ):
            with self.subTest(line):
                self.assertEqual(self.sites(line), [])

    def test_a_namespace_named_by_a_variable_and_labelled_above_restricted_is_a_site(self):
        heredoc = f"kubectl apply -f - <<EOF\n{namespace_doc('$NS', enforce='privileged')}EOF\n"
        self.assertEqual(self.sites(heredoc), [("name", "$NS")])
        self.assertEqual(self.sites(f'kubectl label ns "$NS" {KEY}/enforce=baseline'), [("name", "$NS")])
        self.assertEqual(self.sites(namespace_doc("${NS}", warn="baseline"), "yaml"), [("name", "${NS}")])
        terraform = f'name = var.name\nlabels = {{ "{KEY}/enforce" = "privileged" }}\n'
        self.assertEqual(self.sites(terraform, "terraform"), [("name", "var.name")])

    def test_more_key_and_level_forms_are_sites(self):
        cases = {
            f'kubectl label ns x {KEY}/"$MODE"=privileged': "key",
            f"PSA={KEY}; kubectl label ns x $PSA/enforce=$L": "key",
            f'PSA="{KEY}/"': "key",
            f"kubectl label ns x {KEY}/en\"force\"=privileged": "key",
            f'kubectl patch ns x --type=json -p \'[{{"op":"add","path":"/metadata/labels/{KEY}~1enforce","value":"privileged"}}]\'': "key",
            f"jq -n --argjson k '\"{KEY}/enforce\"' '{{}}'": "key",
            f'kubectl patch ns x -p "{{\\"metadata\\":{{\\"labels\\":{{\\"{KEY}/enforce\\":\\"$LVL\\"}}}}}}"': "level",
        }  # fmt: skip
        for line, kind in cases.items():
            with self.subTest(line):
                self.assertEqual([k for k, _ in self.sites(line)], [kind])
        for line in (
            f'kubectl patch ns x -p "{{\\"metadata\\":{{\\"labels\\":{{\\"{KEY}/enforce\\":\\"baseline\\"}}}}}}"',
            'cp "$WORK/audit-cluster/a.yaml" b',
            f"X={KEY}/enforce-version",
        ):
            with self.subTest(line):
                self.assertEqual(self.sites(line), [])

    def test_a_terraform_name_written_as_a_call_is_kept_as_written(self):
        text = f'name = lower("A")\nlabels = {{ "{KEY}/enforce" = "privileged" }}\n'
        self.assertEqual([u.namespace for u in rg.labels_in_terraform(text, "t.tf")], ['lower("A")'])
        self.assertEqual(self.sites(text, "terraform"), [("name", 'lower("A")')])

    def test_a_variable_name_at_restricted_is_not_a_site(self):
        heredoc = f"kubectl apply -f - <<EOF\n{namespace_doc('$NS', enforce='restricted')}EOF\n"
        self.assertEqual(self.sites(heredoc), [])
        self.assertEqual(self.sites(f"kubectl label ns <NS> {KEY}/enforce=restricted"), [])

    def test_a_here_string_does_not_open_a_heredoc(self):
        lines = ['bash -n <<<"$acc" || continue', "cat <<YAML", "a: 1", "YAML", "echo after"]
        self.assertEqual(rg._heredoc_spans(lines), [(1, 2, 3)])

    def test_a_for_loop_is_counted_only_over_literal_words(self):
        self.assertEqual(rg.loop_iterations('for s in "$A restricted" "$B privileged"; do'), 2)
        self.assertEqual(rg.loop_iterations("for n in a b c"), 3)
        for line in ("for n in $NAMES; do", "for n in $(ls); do", "for n in *.yaml; do", "for n in {1..3}; do",
                     "while read -r n; do"):  # fmt: skip
            with self.subTest(line):
                self.assertIsNone(rg.loop_iterations(line))


class LiteralAnnotationTests(unittest.TestCase):
    """Annotations at the calls of a helper, the heredocs they run in, and loops."""

    def check(self, text, language="shell"):
        uses, problems, _ = rg.check_literals(text.split("\n"), language, lambda i: f"lab.sh:{i + 1}")
        return {(u.namespace, u.level, u.where) for u in uses}, problems

    def assertNotLiteral(self, problems, *needles):
        self.assertTrue(problems, "expected a problem")
        joined = "\n".join(problems)
        self.assertIn(rg.NOT_LITERAL, joined)
        for needle in needles:
            self.assertIn(needle, joined)

    def test_an_unannotated_call_of_a_helper_is_not_a_literal(self):
        uses, problems = self.check(NS_HELPER + "ns p-csi privileged\n")
        self.assertEqual(uses, set())
        self.assertNotLiteral(problems, "lab.sh:12", "it calls ns")

    def test_an_annotated_call_passes_and_counts_as_a_label_where_the_annotation_is(self):
        text = NS_HELPER + "# registry: p-csi privileged\nns p-csi privileged\n"
        self.assertEqual(self.check(text), ({("p-csi", "privileged", "lab.sh:12")}, []))

    def test_an_annotation_is_checked_against_the_call(self):
        cases = {
            "# registry: p-csi baseline\nns p-csi privileged\n": "gives it privileged",
            "# registry: p-other privileged\nns p-csi privileged\n": "does not name",
            "# registry: p-csi privileged dry-run\nns p-csi privileged\n": "is not a dry run",
            "# registry: p-csi none\nns p-csi privileged\n": "gives it privileged",
        }
        for tail, needle in cases.items():
            with self.subTest(tail):
                uses, problems = self.check(NS_HELPER + tail)
                self.assertEqual(uses, set())
                self.assertNotLiteral(problems, needle)

    def test_an_annotation_must_be_directly_above(self):
        uses, problems = self.check(NS_HELPER + "# registry: p-csi privileged\n\nns p-csi privileged\n")
        self.assertEqual(uses, set())
        self.assertNotLiteral(problems, "it calls ns")
        self.assertTrue(any("does not fit" in p for p in problems), problems)

    def test_a_stray_annotation_fits_nothing(self):
        uses, problems = self.check("# registry: p-gone privileged\necho nothing here\n")
        self.assertEqual(uses, set())
        (problem,) = problems
        self.assertIn("does not fit", problem)

    def test_a_malformed_annotation_is_reported_and_prose_is_not(self):
        _, problems = self.check("# registry: p-csi privileged dryrun\n")
        (problem,) = problems
        self.assertIn("must read", problem)
        self.assertEqual(self.check("# registry: tracking server, model registry\n"), (set(), []))

    def test_a_variable_set_in_the_file_names_the_namespace(self):
        text = "CSI_NS=p-csi\n" + NS_HELPER + '# registry: p-csi privileged\nns "$CSI_NS" privileged\n'
        self.assertEqual(self.check(text)[1], [])

    def test_a_call_inside_a_printed_heredoc_is_annotated_above_its_opener(self):
        text = NS_HELPER + "# registry: p-csi privileged\nrun <<'CMD'\nns p-csi privileged\nkubectl get ns\nCMD\n"
        uses, problems = self.check(text)
        self.assertEqual((problems, {u[0] for u in uses}), ([], {"p-csi"}))

    def test_a_wrapper_makes_its_calls_the_ones_to_annotate(self):
        wrapper = 'storage() {\n  ns "$SNAP" restricted; ns "$CSI" privileged\n}\nSNAP=p-snap CSI=p-csi\n'
        one = NS_HELPER + wrapper + "# registry: p-csi privileged\nstorage\n"
        _, problems = self.check(one)
        self.assertNotLiteral(problems, "1 of the 2 namespaces")
        both = NS_HELPER + wrapper + "# registry: p-snap restricted\n# registry: p-csi privileged\nstorage\n"
        uses, problems = self.check(both)
        self.assertEqual((problems, {(n, lv) for n, lv, _ in uses}), ([], {("p-snap", "restricted"), ("p-csi", "privileged")}))

    def test_a_dry_run_chain_needs_dry_run_and_grants_no_label(self):
        text = textwrap.dedent(
            f"""\
            ns_json() {{ jq -nc --arg n "$1" --arg l "$2" --arg k "{KEY}/enforce" '{{metadata: {{name: $n, labels: {{($k): $l}}}}}}'; }}
            ns_dry() {{ ns_json "$1" "$2" | kubectl apply --dry-run=server -f -; }}
            ns_denied() {{ ns_dry p-new privileged 2>&1 | grep -q denied; }}
            wait_until() {{ "$@"; }}
            probe() {{ shift; "$@"; }}
            # registry: p-other none
            ns_json p-other "" | kubectl create -f -
            # registry: p-new privileged dry-run
            wait_until 60 ns_denied
            # registry: p-new none dry-run
            probe unlabelled ns_dry p-new ""
            """
        )
        self.assertEqual(self.check(text), (set(), []))
        _, problems = self.check(text.replace("p-new privileged dry-run", "p-new privileged"))
        self.assertNotLiteral(problems, "is a dry run")

    def test_a_dry_run_of_something_else_in_a_helper_does_not_count(self):
        helper = 'velero_install() {\n  velero install --dry-run -o yaml | kubectl apply -f -\n  ns "$VNS" restricted\n}\nVNS=p-velero\n'
        text = NS_HELPER + helper + "# registry: p-velero restricted\nvelero_install\n"
        self.assertEqual(self.check(text)[1], [])

    def test_a_helper_nothing_calls_cannot_be_annotated(self):
        _, problems = self.check(NS_HELPER)
        self.assertNotLiteral(problems, "nothing in this text calls")

    def test_a_loop_needs_one_annotation_per_namespace_it_makes(self):
        loop = textwrap.dedent(
            f"""\
            A=p-a B=p-b
            # registry: p-a restricted
            # registry: p-b privileged
            for spec in "$A restricted" "$B privileged"; do
              set -- $spec
              cat <<YAML
            kind: Namespace
            metadata:
              name: $1
              labels:
                {KEY}/enforce: $2
            YAML
            done
            """
        )
        uses, problems = self.check(loop)
        self.assertEqual((problems, {(n, lv) for n, lv, _ in uses}), ([], {("p-a", "restricted"), ("p-b", "privileged")}))
        _, problems = self.check(loop.replace("# registry: p-a restricted\n", ""))
        self.assertNotLiteral(problems, "1 of the 2 namespaces")
        _, problems = self.check(loop.replace('"$A restricted" "$B privileged"', "$SPECS"))
        self.assertNotLiteral(problems, "cannot count")

    def test_a_label_outside_any_function_is_annotated_above_its_line_or_heredoc(self):
        heredoc = f"# registry: p-x privileged\nkubectl apply -f - <<EOF\n{namespace_doc('$NS', enforce='privileged')}EOF\nNS=p-x\n"
        uses, problems = self.check(heredoc)
        self.assertEqual((problems, {u[0] for u in uses}), ([], {"p-x"}))
        self.assertNotLiteral(self.check(heredoc.replace("# registry: p-x privileged\n", ""))[1], "`$NS` is not a literal")
        tf = f'resource "kubernetes_namespace" "y" {{\n  metadata {{\n    name = "p-y"\n    labels = {{\n'
        tf += f'      # registry: p-y baseline\n      "{KEY}/enforce" = var.level\n    }}\n  }}\n}}\n'
        uses, problems = self.check(tf, "terraform")
        self.assertEqual((problems, {(n, lv) for n, lv, _ in uses}), ([], {("p-y", "baseline")}))
        self.assertNotLiteral(self.check(tf.replace("# registry: p-y baseline", "# registry: p-z baseline"), "terraform")[1], "does not name")
        envsubst = namespace_doc("p-e", enforce="${LEVEL}").replace("  labels:", "  labels:\n    # registry: p-e privileged")
        self.assertEqual(self.check(envsubst, "yaml")[1], [])
        script = 'LEVEL=baseline\n# registry: p-s privileged\nkubectl label ns p-s "' + KEY + '/enforce=$LEVEL"\n'
        self.assertNotLiteral(self.check(script)[1], "gives it baseline")


class LiteralLoopholeTests(unittest.TestCase):
    """Ways a label could slip past its annotation: each one fails closed."""

    check = LiteralAnnotationTests.check
    assertNotLiteral = LiteralAnnotationTests.assertNotLiteral

    def misfit(self, text, needle):
        uses, problems = self.check(text)
        self.assertTrue(any("does not fit" in p and needle in p for p in problems), problems)
        return uses

    def test_a_call_in_a_for_loop_needs_an_annotation_for_each_word(self):
        loop = 'for s in "a privileged" "b privileged" "c privileged"; do\n  set -- $s; ns $1 $2\ndone\n'
        uses, problems = self.check(NS_HELPER + "# registry: a privileged\n" + loop)
        self.assertNotLiteral(problems, "1 of the 3 namespaces")
        notes = "".join(f"# registry: {n} privileged\n" for n in "abc")
        self.assertEqual(self.check(NS_HELPER + notes + loop)[1], [])

    def test_a_one_line_loop_counts_and_a_loop_it_cannot_count_fails(self):
        one_line = "for n in a b; do ns $n privileged; done\n"
        self.assertNotLiteral(self.check(NS_HELPER + "# registry: a privileged\n" + one_line)[1], "1 of the 2")
        both = "# registry: a privileged\n# registry: b privileged\n"
        self.assertEqual(self.check(NS_HELPER + both + one_line)[1], [])
        reads = "# registry: a privileged\nwhile read -r n; do\n  ns $n privileged\ndone <names\n"
        self.assertNotLiteral(self.check(NS_HELPER + reads)[1], "cannot count")

    def test_none_is_refused_for_a_level_the_gate_cannot_read(self):
        self.misfit(NS_HELPER + '# registry: foo none\nns foo "$LEVEL"\n', "must say which it is")
        self.misfit(f'# registry: foo none\nkubectl label ns foo {KEY}/enforce=$L\n', "must say which it is")
        uses, problems = self.check(NS_HELPER + '# registry: foo privileged\nns foo "$LEVEL"\n')
        self.assertEqual((uses, problems), ({("foo", "privileged", "lab.sh:12")}, []))

    def test_a_trusted_level_is_at_least_the_readable_ones(self):
        both = f'lvl() {{ kubectl label ns "$1" {KEY}/enforce="$2" {KEY}/audit=baseline; }}\n'
        self.misfit(both + '# registry: foo restricted\nlvl foo "$LEVEL"\n', "at least baseline")
        self.assertEqual(self.check(both + '# registry: foo privileged\nlvl foo "$LEVEL"\n')[1], [])

    def test_the_level_is_read_where_the_helper_sends_it(self):
        wrapper = 'mk() { ns foo "$1"; }\n# registry: foo restricted\nmk privileged\n'
        self.misfit(NS_HELPER + wrapper, "gives it privileged")
        self.assertEqual(self.check(NS_HELPER + wrapper.replace("foo restricted", "foo privileged"))[1], [])
        inside = f"mkns() {{\n  kubectl label ns $1 {KEY}/enforce=privileged\n}}\n"
        self.misfit(inside + "# registry: a none\nmkns a\n", "gives it privileged")
        self.assertEqual(self.check(inside + "# registry: a privileged\nmkns a\n")[1], [])
        fixed = 'priv() { ns "$1" privileged; }\n'
        self.misfit(NS_HELPER + fixed + "# registry: a restricted\npriv a restricted\n", "gives it privileged")
        default = f'dflt() {{ kubectl label ns "$1" {KEY}/enforce="${{2:-privileged}}"; }}\n'
        self.misfit(default + "# registry: a restricted\ndflt a\n", "gives it privileged")
        self.assertEqual(self.check(default + "# registry: a restricted\ndflt a restricted\n")[1], [])
        self.misfit(default + '# registry: a restricted\ndflt a "$LV"\n', "at least privileged")

    def test_a_helper_that_labels_two_namespaces_needs_two(self):
        pair = f'pair() {{\n  kubectl label ns "$1" {KEY}/enforce=$2\n  kubectl label ns "$3" {KEY}/enforce=$4\n}}\n'
        call = "pair a privileged b privileged\n"
        self.assertNotLiteral(self.check(pair + "# registry: a privileged\n" + call)[1], "1 of the 2")
        self.assertEqual(self.check(pair + "# registry: a privileged\n# registry: b privileged\n" + call)[1], [])
        two = f'two() {{ kubectl label ns "$1" "$2" {KEY}/enforce=$3; }}\n# registry: a privileged\ntwo a b privileged\n'
        self.assertNotLiteral(self.check(two)[1], "1 of the 2")

    def test_one_annotation_does_not_cover_two_labels_in_one_heredoc(self):
        run = f"run <<'CMD'\nkubectl label ns a {KEY}/enforce=$L\nkubectl label ns b {KEY}/enforce=$M\nCMD\n"
        problems = self.check("# registry: a privileged\n" + run)[1]
        self.assertTrue(any("lab.sh:4" in p and rg.NOT_LITERAL in p for p in problems), problems)
        docs = f"NS=a\nkubectl apply -f - <<EOF\n{namespace_doc('$NS', enforce='privileged')}---\n{namespace_doc('$OTHER', enforce='privileged')}EOF\n"
        problems = self.check(docs.replace("NS=a\n", "NS=a\n# registry: a privileged\n", 1))[1]
        self.assertTrue(any("$OTHER" in p for p in problems), problems)

    def test_a_terraform_annotation_must_name_the_namespace_not_a_word(self):
        text = f'resource "kubernetes_namespace" "x" {{\n  metadata {{\n    name = var.n\n    # registry: metadata privileged\n    labels = {{ "{KEY}/enforce" = "privileged" }}\n  }}\n}}\n'
        uses, problems, _ = rg.check_literals(text.split("\n"), "terraform", lambda i: f"m.tf:{i + 1}")
        self.assertEqual(uses, [])
        self.assertTrue(any("does not fit" in p for p in problems), problems)

    def test_a_call_after_a_definition_on_its_line_is_a_call(self):
        text = f'ns() {{ kubectl label ns "$1" {KEY}/enforce=$2; }}; ns a privileged\n# registry: b baseline\nns b baseline\n'
        self.assertNotLiteral(self.check(text)[1], "lab.sh:1")

    def test_label_targets_skip_flags_values_and_redirects(self):
        for tail in ("-o name", "--context kind-x", "2>&1", "> /dev/null", "--field-manager x --overwrite"):
            with self.subTest(tail):
                self.assertEqual(rg._label_targets(f"kubectl label ns a {KEY}/enforce=$L {tail}"), ["a"])
        self.assertEqual(rg._label_targets(f"kubectl label ns --context kind-x a b {KEY}/enforce=$L"), ["a", "b"])

    def test_a_fixed_call_in_a_retry_loop_needs_one_annotation(self):
        retry = "for i in 1 2 3; do ns a privileged && break; sleep 1; done\n"
        self.assertEqual(self.check(NS_HELPER + "# registry: a privileged\n" + retry)[1], [])
        nested = 'for a in x y; do for b in p q r; do ns "$a-$b" privileged; done; done\n'
        self.assertNotLiteral(self.check(NS_HELPER + nested)[1], "0 of the 6")
        continued = "# registry: a privileged\nfor n in a \\\n  b c; do\n  ns $n privileged\ndone\n"
        self.assertNotLiteral(self.check(NS_HELPER + continued)[1], "1 of the 3")

    def test_an_unknown_sender_on_the_way_is_not_a_dry_run(self):
        text = f"# registry: a privileged dry-run\nkubectl label --dry-run=server ns a {KEY}/enforce=$L; $K label ns a {KEY}/enforce=$L\n"
        self.misfit(text, "is not a dry run")

    def test_arguments_move_with_shift_and_set(self):
        shifted = NS_HELPER + 'w() { local ns=$1; shift; ns "$ns" "$@"; }\n# registry: lab baseline\nw lab privileged\n'
        self.misfit(shifted, "gives it privileged")
        self.assertEqual(self.check(shifted.replace("lab baseline", "lab privileged"))[1], [])
        reset = NS_HELPER + 'w() { set -- "$2" "$1"; ns "$1" "$2"; }\n# registry: lab baseline\nw privileged lab\n'
        self.misfit(reset, "gives it privileged")

    def test_a_helper_reads_the_variables_it_sets(self):
        copy = f'w() {{ local ns="$1" lvl="$2"; kubectl label ns "$ns" "{KEY}/enforce=${{lvl}}"; }}\n'
        self.misfit(copy + "# registry: lab restricted\nw lab privileged\n", "gives it privileged")
        self.assertEqual(self.check(copy + "# registry: lab privileged\nw lab privileged\n")[1], [])
        maybe = f'lvl=privileged\nw() {{ [ -n "$2" ] && lvl=restricted; kubectl label ns "$1" {KEY}/enforce="$lvl"; }}\n'
        self.misfit(maybe + "# registry: lab restricted\nw lab x\n", "gives it privileged")
        own = maybe.replace("&& lvl=restricted", "&& true; local lvl=restricted")
        self.assertEqual(self.check(own + "# registry: lab restricted\nw lab x\n")[1], [])
        default = f'LEVEL="${{LEVEL:-privileged}}"\n# registry: lab restricted\nkubectl label ns lab {KEY}/enforce="$LEVEL"\n'
        self.misfit(default, "at least privileged")
        for later in ('LV+=""', 'LV=$(echo "$LV")'):
            text = f"LV=privileged\n{later}\n# registry: lab restricted\nkubectl label ns lab {KEY}/enforce=$LV\n"
            self.misfit(text, "at least privileged")

    def test_a_loop_over_a_command_substitution_is_reported(self):
        for head in ("for ns in $(cat list); do", "for ns in `cat list`; do", 'for ns in "$(cat list)"; do'):
            with self.subTest(head):
                text = f'{head}\n  kubectl label ns "$ns" {KEY}/enforce=privileged --overwrite\ndone\n'
                self.assertNotLiteral(self.check(text)[1], "cannot count")

    def test_a_level_in_single_quotes_is_read(self):
        patch = (
            "kubectl patch ns lab --type=json -p "
            f"'[{{\"op\":\"add\",\"path\":\"/metadata/labels/{KEY}~1enforce\",\"value\":\"privileged\"}}]'\n"
        )
        self.misfit("# registry: lab none\n" + patch, "gives it privileged")
        self.assertEqual(self.check("# registry: lab privileged\n" + patch)[1], [])
        jq = f"kubectl get ns lab -o json | jq --arg k {KEY}/enforce '.metadata.labels[$k]=\"privileged\"' | kubectl replace -f -\n"
        self.misfit("# registry: lab none\n" + jq, "gives it privileged")
        self.assertEqual(self.check("# registry: lab privileged\n" + jq)[1], [])
        env = f"kubectl get ns lab -o json | jq --arg k {KEY}/enforce '.metadata.labels[$k]=env.LV' | kubectl replace -f -\n"
        self.misfit("# registry: lab none\n" + env, "cannot read the level")

    def test_a_namespace_labelled_twice_needs_one_annotation(self):
        two = f'mk() {{\n  kubectl label ns "$1" {KEY}/enforce=$2\n  kubectl label ns "$1" {KEY}/warn=$2\n}}\n'
        self.assertEqual(self.check(two + "# registry: lab baseline\nmk lab baseline\n")[1], [])
        modes = f"# registry: lab privileged\nfor m in enforce audit warn; do kubectl label ns lab {KEY}/$m=privileged; done\n"
        self.assertEqual(self.check(modes)[1], [])

    def test_a_continued_label_is_annotated_above_its_first_line(self):
        text = f"# registry: lab privileged\nkubectl label ns lab \\\n  {KEY}/enforce=$LV\n"
        self.assertEqual(self.check(text), ({("lab", "privileged", "lab.sh:1")}, []))
        helper = f'mk() {{\n  kubectl label ns "$1" \\\n    {KEY}/enforce=$2\n}}\n# registry: lab baseline\nmk lab privileged\n'
        self.misfit(helper, "gives it privileged")

    def test_a_dry_run_heredoc_and_name_output_are_dry_runs(self):
        doc = namespace_doc("lab", enforce="$LV")
        heredoc = f"# registry: lab privileged dry-run\nkubectl apply --dry-run=server -f - <<EOF\n{doc}EOF\n"
        self.assertEqual(self.check(heredoc), (set(), []))
        piped = f"# registry: lab privileged dry-run\ncat <<EOF | kubectl apply --dry-run=server -f -\n{doc}EOF\n"
        self.assertEqual(self.check(piped), (set(), []))
        named = f"# registry: lab privileged dry-run\nkubectl label ns lab {KEY}/enforce=$LV --dry-run=server -o name\n"
        self.assertEqual(self.check(named), (set(), []))

    def test_two_labels_on_one_line_are_read_apart(self):
        text = f"# registry: b restricted\nkubectl label ns a {KEY}/enforce=privileged && kubectl label ns b {KEY}/enforce=$LV\n"
        self.assertEqual(self.check(text), ({("b", "restricted", "lab.sh:1")}, []))

    def test_a_label_by_selector_names_no_namespace(self):
        self.misfit(f"# registry: lab privileged\nkubectl label ns -l tier=lab {KEY}/enforce=$LV\n", "does not name")

    def test_an_exported_name_keeps_its_value(self):
        text = NS_HELPER + 'NS=a\nexport NS\n# registry: a privileged\nns "$NS" privileged\n'
        self.assertEqual(self.check(text), ({("a", "privileged", "lab.sh:14")}, []))
        self.misfit(text.replace("export NS", "local NS"), "does not name")

    def test_a_loop_whose_variable_a_call_does_not_use_labels_the_same_namespaces(self):
        notes = "".join(f"# registry: {n} privileged\n" for n in "pqr")
        loop = "for a in x y; do for b in p q r; do ns $b privileged; done; done\n"
        self.assertEqual(self.check(NS_HELPER + notes + loop)[1], [])

    def test_a_name_read_or_appended_later_names_nothing(self):
        for later in ("read -r NS", "NS+=x", "printf -v NS %s b"):
            with self.subTest(later):
                text = NS_HELPER + f'NS=a\n{later}\n# registry: a privileged\nns "$NS" privileged\n'
                self.misfit(text, "does not name")

    def test_a_loop_over_names_takes_the_level_on_the_call(self):
        loop = "for n in a b; do\n  ns $n privileged\ndone\n"
        self.assertEqual(self.check(NS_HELPER + "# registry: a privileged\n# registry: b privileged\n" + loop)[1], [])
        self.misfit(NS_HELPER + "# registry: a none\n# registry: b none\n" + loop, "gives it privileged")

    def test_a_dry_run_that_prints_a_manifest_or_is_applied_is_not_a_dry_run(self):
        sent = (
            f"kubectl create ns foo --dry-run=client -o yaml | kubectl label --local -f - {KEY}/enforce=$L -o yaml "
            "| kubectl apply -f -\n"
        )
        self.misfit("# registry: foo privileged dry-run\n" + sent, "is not a dry run")
        self.assertEqual(self.check("# registry: foo privileged\n" + sent)[1], [])
        kept = f"kubectl create ns foo --dry-run=client -o yaml | kubectl label --local -f - {KEY}/enforce=$L -o yaml >ns.yaml\n"
        self.misfit("# registry: foo privileged dry-run\n" + kept, "is not a dry run")
        self.misfit(f"# registry: foo privileged dry-run\nkubectl label ns foo {KEY}/enforce=$L --dry-run=none\n", "is not")
        server = f"kubectl label ns foo {KEY}/enforce=$L --dry-run=server\n"
        self.assertEqual(self.check("# registry: foo privileged dry-run\n" + server), (set(), []))

    def test_a_helper_run_by_another_command_is_a_call(self):
        for call in ("sudo ns b privileged", "retry 3 ns b privileged", ">/dev/null ns b privileged",
                     "2>&1 ns b privileged", "f=ns; $f b privileged"):  # fmt: skip
            with self.subTest(call):
                self.assertNotLiteral(self.check(NS_HELPER + call + "\n")[1], "it calls ns")
                self.assertEqual(self.check(NS_HELPER + "# registry: b privileged\n" + call + "\n")[1], [])
        uses, problems = self.check(NS_HELPER + "# registry: b privileged\nns b privileged\nkubectl get ns b\n")
        self.assertEqual(problems, [])

    def test_the_namespace_must_be_the_one_labelled(self):
        for call in ("ns foo privileged --reason bar", 'ns foo privileged "bar"', "echo bar && ns foo privileged"):
            with self.subTest(call):
                self.misfit(NS_HELPER + f"# registry: bar privileged\n{call}\n", "does not name")
        self.misfit(NS_HELPER + "# registry: foo privileged\nns foo,bar privileged\n", "does not name")
        other = f"kubectl get ns foo; kubectl label ns bar {KEY}/enforce=$L\n"
        self.misfit("# registry: foo privileged\n" + other, "does not name")
        self.misfit(f"# registry: foo privileged\necho foo | kubectl label ns $N {KEY}/enforce=privileged\n", "does not")

    def test_a_variable_set_to_two_names_names_neither(self):
        text = NS_HELPER + 'N=foo\n# registry: foo privileged\nns "$N" privileged\nN=bar\n# registry: foo privileged\nns "$N" privileged\n'
        uses, problems = self.check(text)
        self.assertEqual(uses, set())
        self.assertNotLiteral(problems, "does not name")

    def test_a_kubectl_label_of_two_namespaces_needs_two(self):
        label = f"kubectl label ns foo bar {KEY}/enforce=$L\n"
        self.assertNotLiteral(self.check("# registry: foo privileged\n" + label)[1], "1 of the 2")
        self.assertEqual(self.check("# registry: foo privileged\n# registry: bar privileged\n" + label)[1], [])

    def test_more_annotations_than_namespaces_fail(self):
        text = NS_HELPER + '# registry: foo baseline\n# registry: foo privileged\nns foo "$LEVEL"\n'
        problems = self.check(text)[1]
        self.assertTrue(any("2 registry annotations fit" in p for p in problems), problems)

    def test_a_label_that_reads_its_object_from_a_pipe_is_named_by_an_earlier_stage(self):
        piped = f"kubectl create ns foo --dry-run=client -o yaml | kubectl label --local -f - {KEY}/enforce=$L -o yaml | kubectl apply -f -\n"
        self.assertEqual(self.check("# registry: foo privileged\n" + piped), ({("foo", "privileged", "lab.sh:1")}, []))
        audit = piped.replace("=$L ", f"=$L {KEY}/audit=privileged ")
        self.misfit("# registry: foo restricted\n" + audit, "at least privileged")


class LiteralTreeTests(unittest.TestCase):
    """The rule over a tree: what is read, what is exempt, and the backstop."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name) / "guide"
        self.work = Path(self._tmp.name) / "work"
        self.work.mkdir()
        write(self.root, "examples/ns.yaml", namespace_doc("bookstore", enforce="restricted"))

    def scan(self):
        return rg.scan_labels(self.root, self.work)

    def test_a_lab_script_and_a_chapter_fence_are_read(self):
        write(self.root, "examples/labs/l.sh", NS_HELPER + "ns p-csi privileged\n")
        write(self.root, "01-core/01-a.md", "# A\n\n" + fenced(f"kubectl label ns x {KEY}/enforce=$L\n", "bash"))
        problems = self.scan().nonliteral
        self.assertTrue(any("l.sh:12" in p for p in problems), problems)
        self.assertTrue(any("01-a.md:4" in p for p in problems), problems)

    def test_an_annotated_script_labels_its_namespace(self):
        write(self.root, "examples/labs/l.sh", NS_HELPER + "# registry: p-csi privileged\nns p-csi privileged\n")
        scan = self.scan()
        self.assertEqual(scan.nonliteral, [])
        self.assertIn(("p-csi", "privileged"), {(u.namespace, u.level) for u in scan.uses})
        self.assertEqual(rg.found_namespaces(scan)["p-csi"][1], [f"{(self.root / 'examples/labs/l.sh').as_posix()}:12"])

    def test_output_evidence_and_rego_are_not_read_for_sites(self):
        write(self.root, "01-core/01-a.md", "# A\n\n<!-- gate: output -->\n\n" + fenced(f"    {KEY}/enforce: $2\n", "text"))
        write(self.root, "examples/security-lab/evidence/l.txt", f"    {KEY}/enforce: $2\n")
        write(self.root, "examples/policy/p_test.rego", f'ns := {{"labels": {{"{KEY}/enforce": level}}}}\n')
        self.assertEqual(self.scan().nonliteral, [])

    def test_a_name_in_evidence_is_still_reported(self):
        write(self.root, "examples/security-lab/evidence/l.txt", f'$ kubectl label ns "$NS" {KEY}/enforce=privileged\n')
        (problem,) = self.scan().nonliteral
        self.assertIn("`$NS`", problem)

    def test_a_use_no_site_accounts_for_is_reported(self):
        dropped = [rg.LabelUse("x", "enforce", "$L", "a.yaml"), rg.LabelUse("$NS", "enforce", "privileged", "b.sh")]
        self.assertEqual(len(rg.unexplained(dropped, [], "f")), 2)
        sites = [rg.Site(0, "level", "$L", ""), rg.Site(1, "name", "$NS", "")]
        self.assertEqual(rg.unexplained(dropped, sites, "f"), [])

    def test_a_kustomize_directory_is_read_through_its_render(self):
        self.assertEqual(rg._literal_exempt(Path("k/base/ns.yaml"), {Path("k")}), "kustomize")
        self.assertEqual(rg._literal_exempt(Path("x/evidence/a.txt"), set()), "output")
        self.assertIsNone(rg._literal_exempt(Path("x/labs/a.sh"), {Path("k")}))
        self.assertIsNone(rg._literal_exempt(Path("k/run.sh"), {Path("k")}))

    def test_a_script_in_a_kustomize_directory_is_read(self):
        write(self.root, "examples/kust/kustomization.yaml", "resources: []\n")
        write(self.root, "examples/kust/run.sh", f"kubectl label ns $N {KEY}/enforce=$L\n")
        rg.gr.find_overlays = lambda root: []  # restored below; the script is what is under test
        self.addCleanup(setattr, rg.gr, "find_overlays", ORIGINAL_FIND_OVERLAYS)
        problems = self.scan().nonliteral
        self.assertTrue(any("run.sh:1" in p for p in problems), problems)

    def test_a_kustomize_manifest_keeps_its_uses_as_written(self):
        write(self.root, "examples/kust/kustomization.yaml", "resources: []\n")
        write(self.root, "examples/kust/ns.yaml", namespace_doc("$NS", enforce="privileged"))
        rg.gr.find_overlays = lambda root: []
        self.addCleanup(setattr, rg.gr, "find_overlays", ORIGINAL_FIND_OVERLAYS)
        scan = self.scan()
        self.assertEqual(scan.nonliteral, [])
        self.assertIn(("$NS", "privileged"), {(u.namespace, u.level) for u in scan.uses})

    @unittest.skipUnless(HAVE_KUBECTL, "kubectl is not on PATH")
    def test_a_kustomize_source_is_exempt_but_its_render_is_not(self):
        write(self.root, "examples/kust/kustomization.yaml", "resources:\n  - ns.yaml\n")
        write(self.root, "examples/kust/ns.yaml", namespace_doc("k-ns", enforce="$(LEVEL)"))
        (problem,) = self.scan().nonliteral
        self.assertIn("[", problem)  # the rendered overlay, not the source file
        self.assertIn("$(LEVEL)", problem)


class NamespaceRegistryTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        write(self.tmp / "guide", "01-core/01-a.md", "# A\n")

    def load(self, *entries, raw=None):
        path = self.tmp / "ns.yaml"
        path.write_text(raw if raw is not None else ns_registry_text(*entries), encoding="utf-8")
        return rg.load_namespace_registry(path, TODAY, self.tmp / "guide")

    def test_a_sound_entry_has_no_problems(self):
        registry = self.load(ns_entry())
        self.assertEqual((registry.problems, [e.problems for e in registry.entries]), ([], [()]))

    def test_a_comment_only_file_is_empty(self):
        registry = self.load(raw="# none yet\n")
        self.assertEqual((registry.entries, registry.problems), ([], []))

    def test_each_way_an_entry_can_be_unsound(self):
        cases = {
            "no reason": ns_entry(reason=" "),
            "no reason key": ns_entry(reason=None),
            "no citation": ns_entry(upstream=""),
            "no namespace": ns_entry(namespace=None),
            "not a namespace name": ns_entry(namespace="Not_A_Name"),
            "restricted is not an exception": ns_entry(level="restricted"),
            "unknown level": ns_entry(level="open"),
            "no level": ns_entry(level=None),
            "chapter missing from the guide": ns_entry(chapter="01-core/99-nope.md"),
            "no chapter": ns_entry(chapter=None),
            "expired": ns_entry(expires=TODAY - timedelta(days=1)),
            "expires today": ns_entry(expires=TODAY),
            "too far out": ns_entry(expires=sr.add_months(TODAY, 12) + timedelta(days=1)),
            "no expiry": ns_entry(expires=None),
            "garbled expiry": ns_entry(expires="someday"),
        }
        for name, body in cases.items():
            with self.subTest(name):
                (found,) = self.load(body).entries
                self.assertTrue(found.problems, name)

    def test_the_last_allowed_day_is_twelve_months_out(self):
        (found,) = self.load(ns_entry(expires=sr.add_months(TODAY, 12))).entries
        self.assertEqual(found.problems, ())

    def test_a_namespace_registered_twice_is_a_problem(self):
        registry = self.load(ns_entry(), ns_entry())
        self.assertTrue(any("twice" in p for p in registry.problems), registry.problems)

    def test_only_sound_unique_entries_are_usable_exceptions(self):
        registry = self.load(
            ns_entry("good", "baseline"),
            ns_entry("expired", expires=TODAY - timedelta(days=1)),
            ns_entry("twice"),
            ns_entry("twice", "baseline"),
        )
        usable = rg.usable_exceptions(registry)
        self.assertEqual({name: entry.level for name, entry in usable.items()}, {"good": "baseline"})
        self.assertEqual(usable["good"].chapter, "01-core/01-a.md")

    def test_structure_errors_are_file_problems(self):
        for raw in ("- a\n", "exceptions: nope\n", "exceptions:\n  - text\n", "other: []\n"):
            with self.subTest(raw):
                self.assertTrue(self.load(raw=raw).problems)

    def test_invalid_yaml_is_an_error(self):
        with self.assertRaises(sr.RegistryError):
            self.load(raw="exceptions: [unclosed\n")


class NamespaceCheckTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        write(self.tmp / "guide", "01-core/01-a.md", "# A\n")

    def check(self, uses, *entries):
        path = self.tmp / "ns.yaml"
        path.write_text(ns_registry_text(*entries), encoding="utf-8")
        registry = rg.load_namespace_registry(path, TODAY, self.tmp / "guide")
        return rg.namespace_problems(rg.TreeScan(uses, []), registry)

    @staticmethod
    def use(namespace, mode, level, where="a.md"):
        return rg.LabelUse(namespace, mode, level, where)

    def test_a_registered_namespace_in_use_is_clean(self):
        uses = [self.use("psa-lab", "enforce", "privileged"), self.use("bookstore", "enforce", "restricted")]
        self.assertEqual(self.check(uses, ns_entry()), [])

    def test_an_unregistered_namespace_above_restricted_is_named_with_where(self):
        problems = self.check([self.use("falco", "enforce", "privileged", "falco.tf")])
        (message,) = problems
        for needle in ("falco", "privileged", "falco.tf", "not registered"):
            self.assertIn(needle, message)

    def test_a_registered_namespace_nothing_uses_is_stale(self):
        (message,) = self.check([self.use("bookstore", "enforce", "restricted")], ns_entry())
        self.assertIn("psa-lab", message)
        self.assertIn("no longer", message)

    def test_a_namespace_now_restricted_everywhere_is_stale(self):
        (message,) = self.check([self.use("psa-lab", "enforce", "restricted")], ns_entry())
        self.assertIn("no longer", message)

    def test_the_registered_level_must_be_the_one_in_use(self):
        (low,) = self.check([self.use("psa-lab", "enforce", "privileged")], ns_entry(level="baseline"))
        self.assertIn("privileged", low)
        (high,) = self.check([self.use("psa-lab", "enforce", "baseline")], ns_entry(level="privileged"))
        self.assertIn("baseline", high)

    def test_the_most_permissive_mode_decides_the_level(self):
        uses = [self.use("psa-lab", "enforce", "baseline"), self.use("psa-lab", "warn", "privileged")]
        self.assertEqual(self.check(uses, ns_entry(level="privileged")), [])

    def test_an_unsound_entry_is_reported_even_when_the_namespace_matches(self):
        problems = self.check([self.use("psa-lab", "enforce", "privileged")], ns_entry(reason=""))
        self.assertTrue(any("reason" in p for p in problems), problems)

    def test_unattached_labels_are_problems(self):
        path = self.tmp / "ns.yaml"
        path.write_text(ns_registry_text(), encoding="utf-8")
        registry = rg.load_namespace_registry(path, TODAY, self.tmp / "guide")
        problems = rg.namespace_problems(rg.TreeScan([], ["ctrl.go: 1 label"]), registry)
        self.assertEqual(problems, ["ctrl.go: 1 label"])


class RegistryGateCliTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.root = self.tmp / "guide"
        write(self.root, "01-core/01-a.md", LAB_CHAPTER)
        self.ns_file = self.tmp / "ns.yaml"
        self.ns_file.write_text(ns_registry_text(ns_entry()), encoding="utf-8")
        self.scanner_file = self.tmp / "ignore.yaml"
        self.scanner_file.write_text("# nothing excepted\n", encoding="utf-8")

    def run_gate(self, *args, namespaces=True, scanner=True):
        # Pin the day to TODAY, so a run that crosses 00:00 UTC cannot make the
        # gate and the dates the tests built from TODAY disagree. A test's own
        # --today comes later in argv and wins.
        argv = ["--root", str(self.root), "--scan", str(self.tmp), "--trivy", "no-such-trivy-binary"]
        argv += ["--today", TODAY.isoformat()]
        if namespaces:
            argv += ["--namespace-registry", str(self.ns_file)]
        if scanner:
            argv += ["--scanner-registry", str(self.scanner_file)]
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            rc = rg.main([*argv, *args])
        self.output = out.getvalue()
        return rc

    def test_a_tree_and_registry_that_agree_pass(self):
        self.assertEqual(self.run_gate(), 0, self.output)
        self.assertIn("registry gate", self.output)

    def test_an_unregistered_namespace_fails_and_is_named(self):
        self.ns_file.write_text(ns_registry_text(), encoding="utf-8")
        self.assertEqual(self.run_gate(), 1)
        self.assertIn("psa-lab", self.output)

    def test_a_stale_registration_fails(self):
        self.ns_file.write_text(ns_registry_text(ns_entry(), ns_entry("falco")), encoding="utf-8")
        self.assertEqual(self.run_gate(), 1)
        self.assertIn("falco", self.output)

    def test_an_expired_and_a_too_distant_entry_fail(self):
        for expires in (TODAY - timedelta(days=1), sr.add_months(TODAY, 12) + timedelta(days=1)):
            with self.subTest(expires=expires):
                self.ns_file.write_text(ns_registry_text(ns_entry(expires=expires)), encoding="utf-8")
                self.assertEqual(self.run_gate(), 1)
                self.assertIn("expire", self.output)

    def test_today_can_be_pinned_for_a_repeatable_run(self):
        self.ns_file.write_text(ns_registry_text(ns_entry(expires=date(2030, 1, 1))), encoding="utf-8")
        self.assertEqual(self.run_gate("--today", "2029-12-31"), 0, self.output)
        self.assertEqual(self.run_gate("--today", "2030-01-01"), 1)

    def test_a_label_no_reader_can_attach_fails(self):
        write(self.root, "examples/ctrl.go", 'ns.Labels["pod-security.kubernetes.io/enforce"] = "privileged"\n')
        self.assertEqual(self.run_gate(), 1)
        self.assertIn("ctrl.go", self.output)

    def test_a_tree_with_no_restricted_label_at_all_means_the_reader_is_blind(self):
        (self.root / "01-core/01-a.md").write_text(
            fenced("kubectl label ns psa-lab pod-security.kubernetes.io/enforce=privileged\n", "bash"), encoding="utf-8"
        )
        self.assertEqual(self.run_gate(), 2)
        self.assertIn("restricted", self.output)

    def test_a_missing_root_or_registry_exits_two(self):
        self.assertEqual(self.run_gate("--root", str(self.tmp / "nope")), 2)
        self.assertEqual(self.run_gate("--namespace-registry", str(self.tmp / "absent.yaml")), 2)
        self.assertEqual(self.run_gate("--scanner-registry", str(self.tmp / "absent.yaml")), 2)

    def test_an_unreadable_registry_exits_two(self):
        self.ns_file.write_text("exceptions: [unclosed\n", encoding="utf-8")
        self.assertEqual(self.run_gate(), 2)

    def test_an_absent_default_registry_is_an_empty_one(self):
        with mock.patch.object(rg, "DEFAULT_NAMESPACE_REGISTRY", self.tmp / "none.yaml"):
            self.assertEqual(self.run_gate(namespaces=False), 1)
        self.assertIn("psa-lab", self.output)

    def test_the_report_lists_what_was_found(self):
        report = self.tmp / "report.json"
        self.assertEqual(self.run_gate("--report", str(report)), 0, self.output)
        data = json.loads(report.read_text(encoding="utf-8"))
        self.assertEqual(data["problems"], [])
        self.assertIn(["psa-lab", "privileged"], [[n["namespace"], n["level"]] for n in data["namespaces"]])

    def test_a_trivyignore_text_file_is_a_suppression_outside_the_registry(self):
        write(self.root, "examples/.trivyignore", "KSV-0012\n")
        self.assertEqual(self.run_gate(), 1)
        self.assertIn("outside the registry", self.output)

    def test_a_second_yaml_ignore_file_is_a_suppression_outside_the_registry(self):
        write(self.root, "examples/app/.trivyignore.yaml", "misconfigurations: []\n")
        self.assertEqual(self.run_gate(), 1)
        self.assertIn("outside the registry", self.output)

    def test_trivy_is_not_needed_while_the_scanner_registry_is_empty(self):
        self.assertEqual(self.run_gate(), 0, self.output)

    @unittest.skipUnless(HAVE_HELM, "helm is not on PATH")
    def test_a_label_set_only_by_a_values_file_is_found_and_must_be_registered(self):
        template = f"apiVersion: v1\nkind: Namespace\nmetadata:\n  name: web\n  labels:\n    pod-security.kubernetes.io/enforce: {{{{ .Values.level }}}}\n"
        make_chart(self.root / "examples", template=template, **{"values-priv.yaml": "level: privileged\n"})
        write(self.root / "examples/helm/web", "values.yaml", "level: restricted\n")
        self.assertEqual(self.run_gate(), 1)
        self.assertIn("web", self.output)
        self.ns_file.write_text(ns_registry_text(ns_entry(), ns_entry("web")), encoding="utf-8")
        self.assertEqual(self.run_gate(), 0, self.output)


class ScannerEntryUnitTests(unittest.TestCase):
    """Which scanner entries still match a finding, with the findings handed in."""

    def entries(self, *items):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "i.yaml"
            path.write_text(registry_text(*items), encoding="utf-8")
            return sr.load(path, TODAY).entries

    def test_an_entry_matches_a_finding_with_its_id_at_one_of_its_paths(self):
        (e,) = self.entries(entry("KSV-0012", ["a/*.yaml", "b/c.yaml"]))
        self.assertTrue(rg.entry_matches(e, [("b/c.yaml", "KSV-0012", False)]))
        self.assertTrue(rg.entry_matches(e, [("a/x.yaml", "AVD-KSV-0012", False)]))

    def test_the_wrong_id_or_the_wrong_path_matches_nothing(self):
        (e,) = self.entries(entry("KSV-0012", ["a/*.yaml"]))
        self.assertFalse(rg.entry_matches(e, [("a/x.yaml", "KSV-0014", False)]))
        self.assertFalse(rg.entry_matches(e, [("z/x.yaml", "KSV-0012", False)]))
        self.assertFalse(rg.entry_matches(e, []))

    def test_a_rendered_directory_finding_matches_a_path_inside_it(self):
        (e,) = self.entries(entry("KSV-0012", ["c/templates/*.yaml"]))
        self.assertTrue(rg.entry_matches(e, [("c", "KSV-0012", True)]))
        self.assertFalse(rg.entry_matches(e, [("c", "KSV-0012", False)]))

    def test_other_sections_are_read_from_a_plain_trivy_fs_run(self):
        (vuln, secret) = self.entries(
            entry("CVE-2026-1", ["svc/go.mod"], section="vulnerabilities"),
            entry("aws-access-key-id", ["svc/.env"], section="secrets"),
        )
        with mock.patch.object(rg, "trivy_fs_findings", return_value=[("svc/go.mod", "CVE-2026-1")]) as run:
            self.assertEqual(rg.stale_entries([vuln, secret], gate_view=[], scan=["."], trivy="trivy"), [secret])
        self.assertEqual({s for call in run.call_args_list for s in call.args[1]}, {"vuln", "secret"})

    def scanner_problems(self, item, failed):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "i.yaml"
            path.write_text(registry_text(item), encoding="utf-8")
            registry = sr.load(path, TODAY)
        with mock.patch.object(rg, "trivy_fs_findings", return_value=[]):
            return rg.scanner_problems(registry, lambda: [], ["."], "trivy", failed)

    def test_an_unmatched_entry_is_not_called_stale_while_a_render_failed(self):
        failed = ["ml/operator [kustomize build]: kustomize-error: cannot reach the base"]
        problems = self.scanner_problems(entry("KSV-0012", ["ml/operator/**"]), failed)
        self.assertEqual(len(problems), 2, problems)
        self.assertIn("ml/operator [kustomize build]", problems[0])
        self.assertIn("cannot reach the base", problems[0])
        self.assertIn("KSV-0012", problems[1])
        self.assertIn("did not render", problems[1])
        self.assertNotIn("remove the entry", problems[1])

    def test_an_unmatched_entry_is_stale_when_everything_rendered(self):
        (problem,) = self.scanner_problems(entry("KSV-0012", ["ml/operator/**"]), [])
        self.assertIn("remove the entry", problem)

    def test_a_vulnerability_entry_does_not_depend_on_a_render(self):
        (problem,) = self.scanner_problems(
            entry("CVE-2026-1", ["svc/go.mod"], section="vulnerabilities"), ["x [kustomize build]: kustomize-error: no"]
        )
        self.assertIn("remove the entry", problem)


@unittest.skipUnless(HAVE_TRIVY, "trivy is not on PATH")
class ScannerRegistryCliTests(unittest.TestCase):
    """The scanner registry against a real Trivy run without the ignore file."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.root = self.tmp / "guide"
        write(self.root, "01-core/01-a.md", LAB_CHAPTER)
        write(self.root, "examples/bad.yaml", fixture("violating-deployment.yaml"))
        write(self.root, "examples/Dockerfile", "FROM alpine:3.20\nRUN echo hi\n")
        self.ns_file = self.tmp / "ns.yaml"
        self.ns_file.write_text(ns_registry_text(ns_entry()), encoding="utf-8")
        self.scanner_file = self.tmp / "ignore.yaml"

    def run_gate(self, *entries):
        self.scanner_file.write_text(registry_text(*entries), encoding="utf-8")
        argv = [
            "--root", str(self.root), "--also", str(self.root / "examples"), "--scan", str(self.root / "examples"),
            "--namespace-registry", str(self.ns_file), "--scanner-registry", str(self.scanner_file),
        ]  # fmt: skip
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            rc = rg.main(argv)
        self.output = out.getvalue()
        return rc

    def test_entries_that_still_match_a_finding_pass(self):
        self.assertEqual(self.run_gate(entry("KSV-0012", ["**/examples/bad.yaml"])), 0, self.output)

    def test_an_entry_for_a_finding_the_scanner_no_longer_reports_is_stale(self):
        self.assertEqual(self.run_gate(entry("KSV-9999", ["**/examples/bad.yaml"])), 1)
        self.assertIn("KSV-9999", self.output)
        self.assertIn("matches no finding", self.output)

    def test_an_entry_for_a_path_that_reports_nothing_is_stale(self):
        self.assertEqual(self.run_gate(entry("KSV-0012", ["**/examples/gone.yaml"])), 1)
        self.assertIn("matches no finding", self.output)

    def test_an_entry_for_a_hardened_file_is_stale(self):
        write(self.root, "examples/good.yaml", HARDENED)
        self.assertEqual(self.run_gate(entry("KSV-0012", ["**/examples/good.yaml"])), 1)

    def test_a_finding_in_a_chapter_block_counts(self):
        write(self.root, "01-core/02-bad.md", "# B\n\n" + fenced(fixture("violating-deployment.yaml")))
        self.assertEqual(self.run_gate(entry("KSV-0012", ["**/01-core/02-bad.md"])), 0, self.output)

    def test_a_finding_in_a_file_the_static_gate_does_not_read_counts(self):
        findings = rg.trivy_fs_findings([str(self.root / "examples")], ["misconfig"], "trivy")
        dockerfile_ids = sorted({i for target, i in findings if target.endswith("Dockerfile")})
        self.assertTrue(dockerfile_ids, findings)
        self.assertEqual(self.run_gate(entry(dockerfile_ids[0], ["**/examples/Dockerfile"])), 0, self.output)

    def test_an_overlay_that_does_not_build_is_named_and_the_entry_is_kept(self):
        write(self.root, "examples/base/kustomization.yaml", "resources: [bad.yaml]\n")
        write(self.root, "examples/base/bad.yaml", fixture("violating-deployment.yaml"))
        write(self.root, "examples/overlay/kustomization.yaml", "resources: [../base]\n")
        kept = entry("KSV-0012", ["**/examples/overlay"])
        self.assertEqual(self.run_gate(kept), 0, self.output)
        write(self.root, "examples/overlay/kustomization.yaml", "resources: [../base, gone.yaml]\n")
        self.assertEqual(self.run_gate(kept), 1)
        self.assertIn("did not render", self.output)
        self.assertRegex(self.output, r"examples/overlay \[kustomize build\]: .*; its findings could not be read")
        self.assertNotIn("remove the entry", self.output)

    def test_an_expired_entry_fails_even_while_it_matches(self):
        self.assertEqual(
            self.run_gate(entry("KSV-0012", ["**/examples/bad.yaml"], expired_at=TODAY - timedelta(days=1))), 1
        )
        self.assertIn("expired", self.output)

    def test_an_entry_with_no_statement_fails(self):
        self.assertEqual(self.run_gate(entry("KSV-0012", ["**/examples/bad.yaml"], statement="")), 1)
        self.assertIn("statement", self.output)

    def test_trivy_is_run_with_an_empty_ignore_file_and_an_empty_config(self):
        seen = {}

        def fake_run(cmd, **kwargs):
            seen["cmd"], seen["cwd"] = cmd, kwargs.get("cwd")
            ignore = Path(cmd[cmd.index("--ignorefile") + 1])
            seen["ignore_text"] = ignore.read_text(encoding="utf-8")
            return mock.Mock(returncode=0, stdout=json.dumps({"Results": []}), stderr="")

        with mock.patch.object(rg.subprocess, "run", fake_run):
            rg.trivy_fs_findings([str(self.root)], ["misconfig"], "trivy")
        self.assertEqual(seen["ignore_text"].strip(), "")
        self.assertIn("--scanners", seen["cmd"])
        self.assertIn("--config", seen["cmd"])


class GovulncheckEntryTests(unittest.TestCase):
    """A GO- entry: G5 judges it and its paths, and the govulncheck job its use."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve() / "guide"
        self.module = self.root / "examples/plugin"
        for module in (self.module, self.root / "examples/ci/fixtures/bad", self.root / "examples/vendor/dep",
                       self.root / "examples/.terraform/dep", self.root / "other"):
            write(module, "go.mod", "module x\n")

    def problems(self, *items):
        path = self.root / "i.yaml"
        path.write_text(registry_text(*items), encoding="utf-8")
        registry = sr.load(path, TODAY)
        with mock.patch.object(rg, "trivy_fs_findings", return_value=[]):
            return rg.scanner_problems(registry, lambda: [], ["."], "trivy", [], self.root)

    def go_entry(self, path=None, **over):
        return entry("GO-2025-1", [str(path or self.module)], section="vulnerabilities", **over)

    def test_a_sound_entry_is_not_called_stale_by_trivy(self):
        self.assertEqual(self.problems(self.go_entry()), [])

    def test_a_second_entry_for_the_same_id_and_module_fails(self):
        (problem,) = self.problems(self.go_entry(), self.go_entry(f"{self.module}/"))
        self.assertIn("a second entry", problem)
        other = self.root / "examples/other"
        write(other, "go.mod", "module y\n")
        self.assertEqual(self.problems(self.go_entry(), self.go_entry(other)), [])

    def test_the_entry_still_has_to_be_sound_and_unexpired(self):
        (problem,) = self.problems(self.go_entry(expired_at=TODAY - timedelta(days=1)))
        self.assertIn("expired", problem)
        (problem,) = self.problems(self.go_entry(expired_at=sr.add_months(TODAY, 13)))
        self.assertIn("more than 12 months", problem)
        (problem,) = self.problems(self.go_entry(statement=""))
        self.assertIn("statement", problem)

    def test_a_path_that_is_not_a_scanned_module_directory_fails(self):
        examples = self.root / "examples"
        for path in (examples, self.module / "go.mod", f"{examples}/*", examples / "gone", self.root / "other",
                     f"{examples}/./plugin", f"{examples}/plugin/../plugin", examples / "ci/fixtures/bad",
                     examples / "vendor/dep", examples / ".terraform/dep"):
            with self.subTest(path=str(path)):
                (problem,) = self.problems(self.go_entry(path))
                self.assertIn("is not a Go module directory", problem)

    def test_a_go_id_in_another_section_is_still_matched_against_trivy(self):
        (problem,) = self.problems(entry("GO-2025-1", ["a.yaml"]))
        self.assertIn("matches no finding", problem)

    def test_the_command_judges_the_paths_against_its_root(self):
        write(self.root, "01-core/01-a.md", LAB_CHAPTER)
        namespaces = self.root / "ns.yaml"
        namespaces.write_text(ns_registry_text(ns_entry()), encoding="utf-8")
        scanner = self.root / "i.yaml"
        scanner.write_text(registry_text(self.go_entry()), encoding="utf-8")
        argv = ["--root", str(self.root), "--namespace-registry", str(namespaces), "--scanner-registry", str(scanner),
                "--scan", str(self.root / "other")]
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = rg.main(argv)
        self.assertEqual(code, 0, out.getvalue())


class MakefileTests(unittest.TestCase):
    def test_the_makefile_exposes_the_registry_check(self):
        makefile = (Path(__file__).resolve().parents[3] / "Makefile").read_text(encoding="utf-8")
        self.assertIn("\ngates-registry:", makefile)
        recipe = makefile.split("\ngates-registry:")[1].split("\n\n")[0]
        self.assertIn("registry_gate.py", recipe)

    def test_scan_go_runs_the_function_that_ci_runs(self):
        makefile = (Path(__file__).resolve().parents[3] / "Makefile").read_text(encoding="utf-8")
        recipe = makefile.split("\nscan-go:")[1].split("\n##@")[0]
        self.assertIn("ci_run.py govulncheck", recipe)
        self.assertNotIn("govulncheck ./...", recipe)


if __name__ == "__main__":
    unittest.main()
