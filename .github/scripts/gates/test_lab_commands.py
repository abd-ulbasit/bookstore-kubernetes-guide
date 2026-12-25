"""Tests for full-guide/examples/labs/lab.py, without a cluster.

    python -m unittest discover -s .github/scripts/gates

The first classes test the runner on small texts. `EveryLabFile` reads the real
lab files and the real chapters: a chapter edit that a lab file no longer
matches fails there. lab_proof.py proves the commands on a cluster.
"""

from __future__ import annotations

import contextlib
import io
import json
import re
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

REPO = Path(__file__).resolve().parents[3]
LABS = REPO / "full-guide/examples/labs"
sys.path.insert(0, str(LABS))
sys.path.insert(0, str(REPO / ".github/scripts"))

import lab  # noqa: E402
import lab_proof  # noqa: E402

CHAPTER = """# 04: A small chapter

## Hands-on

### 1. Apply it

```sh
kubectl apply -f a.yaml   # the first block
```

<!-- gate: output -->
```sh
kubectl apply -f a.yaml   # output, not a command
```

### 2. Look at it

```yaml
kind: One
```

```yaml
kind: Two
```

```bash
# a comment, not a heading
kubectl get two
```

#### 2a. Look closer

```sh
kubectl describe two
```

### 3. Clean up

```sh
kubectl delete two
```
"""

LAB = """
[lab]
chapter = 02-networking/02-services.md
begin   = 1.
"""


class WithFolder(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def chapter(self, text=CHAPTER):
        path = self.folder / "chapter.md"
        path.write_text(text, encoding="utf-8")
        return lab.Chapter(path)

    def lab(self, text, name="02.02"):
        (self.folder / f"{name}.ini").write_text(text, encoding="utf-8")
        return lab.load(name, self.folder)

    def assertStops(self, pattern, call, *args):
        with self.assertRaisesRegex(lab.Stop, pattern):
            call(*args)


class ReadingAChapter(WithFolder):
    def test_title_and_steps(self):
        chapter = self.chapter()
        self.assertEqual(chapter.title, "A small chapter")
        self.assertEqual(chapter.step_text("2."), "2. Look at it")
        self.assertEqual(chapter.step_text("2a"), "2a. Look closer")
        self.assertStops("0 headings start with '9.'", chapter.step, "9.")

    def test_a_block_is_found_by_a_text_that_only_it_holds(self):
        chapter = self.chapter()
        self.assertEqual(chapter.block("get two").body, "# a comment, not a heading\nkubectl get two\n")
        self.assertStops("0 sh blocks hold 'nothing'", chapter.block, "nothing")
        self.assertStops("4 sh blocks hold 'kubectl'", chapter.block, "kubectl")

    def test_recorded_output_is_never_a_command(self):
        self.assertIn("first block", self.chapter().block("apply -f a.yaml").body)

    def test_yaml_blocks_are_joined(self):
        self.assertEqual(self.chapter().yaml(["kind: One", "kind: Two"]), "kind: One\n---\nkind: Two\n")

    def test_a_json_block_can_be_saved_as_a_file(self):
        chapter = self.chapter(CHAPTER + '\n```json\n{"a": 1}\n```\n')
        self.assertEqual(chapter.yaml(['"a": 1']), '{"a": 1}\n')

    def test_sections_take_a_step_with_its_parts_and_stop_before_the_next(self):
        bodies = [f.body for f in self.chapter().sections("1.", "2.")]
        self.assertEqual(len(bodies), 3)
        self.assertIn("describe two", bodies[-1])


class ReadingALabFile(WithFolder):
    def test_typing_errors_are_named(self):
        for text, message in {
                LAB + "clustre = x\n": "does not know clustre",
                LAB + "[chekc A]\nget = pods\n": r"unknown section \[chekc A\]",
                LAB + "[check A]\nget = pods\nexpect = x\n": "check 'A' needs `step`",
                LAB + "[check A]\nstep = 1.\nhint = h\nexpect = x\n": "exactly one of get, lookup and request",
                LAB + "[check A]\nstep = 1.\nhint = h\nexpect = x\nrequest = http://a/\n": "needs `from`",
                LAB + "[check A]\nstep = 77.\nhint = h\nexpect = x\nget = pods\n": "0 headings start with '77.'",
                "[lab]\nbegin = 1.\n": "needs `chapter`"}.items():
            with self.subTest(message=message):
                self.assertStops(message, self.lab, text)

    def test_a_check_cannot_read_a_secret(self):
        query = "secret db-credentials -n bookstore -o jsonpath={.data.password}"
        self.assertStops("would print a Secret", self.lab,
                         LAB + f"[check A]\nstep = 1.\nhint = h\nexpect = x\nget = {query}\n")
        self.assertStops("would read a Secret", self.lab, LAB + f"[values]\npassword = {query}\n")
        self.lab(LAB + "[values]\ncertificate = secret tls -o jsonpath={.data.tls\\.crt}\n")
        for query in ("secrets -n a -o yaml", "secret/x -o yaml", "secrets.v1. -o yaml", "pods,secrets -o yaml",
                      "--raw /api/v1/namespaces/a/secrets"):
            with self.subTest(query=query):
                self.assertStops("would print a Secret", self.lab,
                                 LAB + f"[check A]\nstep = 1.\nhint = h\nexpect = x\nget = {query}\n")
        # A name that only holds the word is another object.
        self.lab(LAB + "[check A]\nstep = 1.\nhint = h\nexpect = x\nget = role secret-lister -n a\n")

    def test_a_chapter_without_a_file_says_so(self):
        self.assertStops("Chapter 05.04 .* has no lab-start and lab-check", lab.load, "05.04")
        self.assertStops("no chapter 99.01", lab.load, "99.01")
        self.assertStops("Name one chapter", lab.load, "")
        self.assertStops("Name one chapter", lab.load, "../../x")

    def test_after_cannot_run_in_a_circle(self):
        self.lab(LAB + "after = 02.03\n", "02.02")
        self.lab(LAB + "after = 02.02\n", "02.03")
        self.assertStops("circle", lab.ancestors, lab.load("02.02", self.folder), self.folder)


class Steps(WithFolder):
    def steps(self, text, extra=""):
        one = self.lab(LAB + extra)
        one.chapter = self.chapter()
        return lab.compile_steps(one, text)

    def test_each_verb(self):
        steps = self.steps('kubectl get pods\nblock "get two"\nsave two.yaml\nuninstall traefik edge',
                           "[files]\ntwo.yaml = kind: Two\n")
        self.assertEqual(steps[0].script, "kubectl get pods\n")
        self.assertIn("kubectl get two", steps[1].script)
        self.assertEqual(steps[1].label, "02.02, 2. Look at it")
        self.assertEqual(steps[2].file, ("two.yaml", "kind: Two\n"))
        self.assertIn("helm uninstall traefik -n edge", steps[3].script)

    def test_skip_leaves_out_one_block(self):
        self.assertEqual(len(self.steps('sections "1." "3."')), 4)
        self.assertEqual(len(self.steps('sections "1." "3."\nskip "describe two"')), 3)
        self.assertStops("exactly one block", self.steps, 'sections "1." "3."\nskip "kubectl"')

    def test_an_unknown_line_stops(self):
        for line in ("curl http://example.com", "helm install x", 'block "a" "b" "c"', 'block "open'):
            with self.subTest(line=line):
                self.assertStops("02.02.ini", self.steps, line)


class WhatKubectlSays(unittest.TestCase):
    def test_the_first_of_an_empty_list_is_not_a_dump_of_the_list(self):
        stderr = ('error: error executing jsonpath "{.items[0].status.podIP}": Error executing template: array index '
                  'out of bounds: index 0, length 0. Printing more information for debugging the template:\n'
                  '\ttemplate was:\n\t\t{.items[0].status.podIP}\n\tobject given to jsonpath engine was:\n'
                  '\t\tmap[string]interface {}{"items":[]interface {}{}}\n')
        self.assertEqual(lab.short_error(stderr), "nothing matches yet")


class StartingAgain(unittest.TestCase):
    """What lab-start removes from a cluster on which any of the labs was done."""

    DATABASE = ("statefulset/postgres", "service/postgres", "job/db-migrate", "persistentvolumeclaim/data-postgres-0")

    DEPLOYMENTS = ("deployment/orders", "deployment/storefront", "deployment/catalog")  # what 02.02 runs

    def removed(self, chapter_id):
        one = lab.load(chapter_id)
        everyone = [lab.load(i) for i in lab.lab_ids()]
        steps = lab.to_remove(one, [*lab.ancestors(one), one], everyone)
        return [f"{other.id} {step.script}" for other, step in steps]

    def assertRemoves(self, chapter_id, *texts, keeps=()):
        script = "".join(self.removed(chapter_id))
        for text in texts:
            self.assertIn(text, script)
        for text in keeps:
            self.assertNotIn(text, script)

    def test_a_lab_loses_everything_it_made(self):
        self.assertRemoves("02.02", "pod/client", "40-services.yaml", "statefulset/postgres", "job/db-migrate",
                           "persistentvolumeclaim/data-postgres-0", "deployment/catalog", "helm uninstall traefik")

    def test_an_earlier_lab_keeps_what_this_one_starts_from_and_loses_the_rest(self):
        self.assertRemoves("02.03", "pod/client", "namespace netdemo", keeps=(*self.DATABASE, "40-services.yaml", *self.DEPLOYMENTS))
        self.assertRemoves("02.05", "ingress/bookstore", "rewrite-api-prefix", "p02-traefik2",
                           keeps=("helm uninstall traefik", "secret/bookstore-tls", *self.DATABASE, *self.DEPLOYMENTS))

    def test_the_last_lab_goes_first(self):  # after metrics-server, see below
        order = [line.split()[0] for line in self.removed("02.01") if "uninstall metrics-server" not in line]
        self.assertEqual(order, sorted(order, reverse=True))

    def test_a_lab_with_its_own_cluster_touches_no_other(self):
        self.assertEqual({line.split()[0] for line in self.removed("02.07")} - {"02.07"}, set())


class AClusterOfAnotherSize(WithFolder):
    THREE = LAB + "kind-config = examples/security-lab/kind/cluster-three-node.yaml\n"

    def test_the_nodes_of_a_config_are_counted(self):
        self.assertEqual(self.lab(LAB).nodes, 1)
        self.assertEqual(self.lab(self.THREE).nodes, 3)

    def test_it_is_refused_and_nothing_is_deleted(self):
        one = self.lab(self.THREE)
        answer = subprocess.CompletedProcess([], 0, "bookstore-control-plane\n", "")
        with mock.patch.object(lab, "run", return_value=answer) as run:
            self.assertStops("has 1 node.*needs 3(.|\n)*kind delete cluster --name bookstore", lab.same_size, one)
        run.assert_called_once_with(["kind", "get", "nodes", "--name", "bookstore"])

    def test_the_right_size_passes(self):
        answer = subprocess.CompletedProcess([], 0, "a\nb\nc\n", "")
        with mock.patch.object(lab, "run", return_value=answer):
            lab.same_size(self.lab(self.THREE))

    def test_a_lab_of_another_size_is_not_undone(self):
        small, large = self.lab(LAB + "[steps]\nundo = kubectl delete pod one\n", "02.01"), self.lab(self.THREE)
        self.assertEqual(lab.to_remove(large, [large], [small, large]), [])
        self.assertEqual([other.id for other, _ in lab.to_remove(small, [small], [small, large])], ["02.01"])


class MetricsServerGoesFirst(unittest.TestCase):
    """06.01 leaves its API unanswered, and no namespace can be deleted until it is gone."""

    def test_before_the_removals_of_later_labs(self):
        everyone = [lab.load(chapter) for chapter in lab.lab_ids()]
        for chapter in ("01.01", "06.06", "07.05", "08.05"):
            with self.subTest(chapter=chapter):
                target = lab.load(chapter)
                work = lab.to_remove(target, [*lab.ancestors(target), target], everyone)
                self.assertEqual(work[0][1].label, lab.METRICS_SERVER_GOES)


class ClustersOfThreeNodes(unittest.TestCase):
    """The runner takes a cluster of three nodes from 08.01 for Part 04, and the other way round."""

    def test_the_two_configs_give_the_same_zones(self):
        zones = [re.findall(r"zone: (zone-\w)", lab.load(chapter).config_text) for chapter in ("04.02", "08.01")]
        self.assertEqual(zones, [["zone-a", "zone-b"]] * 2)


class AClusterWithOtherPorts(WithFolder):
    """Four nodes each: the capstone publishes two node ports and 06.05 does not."""

    def answers(self, listed):
        def run(args, **_):
            out = listed if args[0] == "docker" else "a\nb\nc\nd\n"
            return subprocess.CompletedProcess(args, 0, out, "")
        return mock.patch.object(lab, "run", side_effect=run)

    PUBLISHED = "6443/tcp -> 127.0.0.1:5000\n30080/tcp -> 0.0.0.0:80\n30443/tcp -> 0.0.0.0:443\n"

    def test_the_ports_of_a_config_are_read(self):
        self.assertEqual(lab.load("09.01").ports, {"30080", "30443"})
        self.assertEqual(lab.load("06.05").ports, set())

    def test_each_refuses_the_cluster_of_the_other(self):
        with self.answers("6443/tcp -> 127.0.0.1:5000\n"):
            lab.same_size(lab.load("06.05"))
            self.assertStops("of no lab(.|\n)*needs 30080, 30443(.|\n)*kind delete cluster", lab.same_size, lab.load("09.01"))
        with self.answers(self.PUBLISHED):
            lab.same_size(lab.load("09.01"))
            self.assertStops("needs a cluster without them", lab.same_size, lab.load("06.05"))

    def test_a_one_node_cluster_with_published_ports_serves_the_labs_of_one_node(self):
        def run(args, **_):  # the cluster of chapter 02.04, step 1
            out = self.PUBLISHED if args[0] == "docker" else "bookstore-control-plane\n"
            return subprocess.CompletedProcess(args, 0, out, "")
        with mock.patch.object(lab, "run", side_effect=run):
            for chapter in ("01.01", "02.04", "02.05", "05.01", "08.02"):
                with self.subTest(chapter=chapter):
                    lab.same_size(lab.load(chapter))


class APortThatIsTaken(WithFolder):
    """09.01 takes ports 80 and 443. A start that cannot have them deletes nothing."""

    def setUp(self):
        super().setUp()
        server = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(server.close)
        self.port = str(server.getsockname()[1])

    def check(self, port, listed=""):
        answer = subprocess.CompletedProcess([], 0, listed, "")
        config = f"extraPortMappings:\n- {{ containerPort: 30080, hostPort: {port} }}\n"
        with mock.patch.object(lab.Lab, "config_text", config), mock.patch.object(lab, "run", return_value=answer):
            lab.ports_free(self.lab(LAB))

    def test_the_ports_of_the_capstone_are_read(self):
        self.assertEqual(lab.load("09.01").host_ports, ["80", "443"])
        self.assertEqual(lab.load("06.05").host_ports, [])

    def test_another_program_on_the_port_stops_the_start(self):
        self.assertStops(f"already uses port {self.port}(.|\n)*Nothing was changed", self.check, self.port)

    def test_the_cluster_that_goes_may_have_it(self):
        self.check(self.port, f"6443/tcp -> 127.0.0.1:5000\n30080/tcp -> 127.0.0.1:{self.port}\n")

    def test_a_free_port_passes(self):
        with socket.create_server(("127.0.0.1", 0)) as server:
            port = server.getsockname()[1]
        self.check(port)

    def test_it_comes_before_anything_is_deleted_created_or_switched(self):
        for clusters in (["bookstore"], []):
            with self.subTest(clusters=clusters):
                self.start_with(clusters)

    def start_with(self, clusters):
        done = []
        with mock.patch.object(lab, "need"), mock.patch.object(lab, "kind_clusters", lambda: clusters), \
                mock.patch.object(lab, "only", lambda _: contextlib.nullcontext({})), \
                mock.patch.object(lab, "guard", lambda *_: done.append("guard")), \
                mock.patch.object(lab, "in_use", lambda _: ["bookstore"]), \
                mock.patch.object(lab, "answers", lambda _: True), \
                mock.patch.object(lab, "run", return_value=subprocess.CompletedProcess([], 0, "", "")), \
                mock.patch.object(lab.Progress, "do", lambda _, label, *__: done.append(label)), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertStops("port 80 and port 443", lab.start, "09.01")
        self.assertEqual(done, [])


class TheProofComparesTheCluster(unittest.TestCase):
    def test_only_objects_that_someone_applied_count(self):
        self.assertEqual(lab_proof.rows("""
Pod          bookstore   client                          <none>
Pod          bookstore   catalog-5d9c7b8d4-x2x7k         ReplicaSet
Namespace    <none>      netdemo                         <none>
Secret       traefik     sh.helm.release.v1.traefik.v1   <none>
Secret       traefik     sh.helm.release.v1.traefik.v3   <none>
Pod          local-path-storage   helper-pod-create-pvc-1   <none>
"""), {"Pod client in bookstore", "Namespace netdemo", "Secret sh.helm.release.v1.traefik in traefik"})

    def test_readings_of_the_metrics_api_are_not_objects(self):
        self.assertLessEqual({"nodes.metrics.k8s.io", "pods.metrics.k8s.io"}, lab_proof.NOT_COMPARED)

    def test_what_is_too_much_and_what_is_missing(self):
        before = {"Service catalog in bookstore", "Job db-migrate in bookstore"}
        self.assertEqual(lab_proof.difference(before, {"Service catalog in bookstore"}), [])
        self.assertEqual(lab_proof.difference({"Service catalog in bookstore"}, before),
                         ["too much: Job db-migrate in bookstore"])
        self.assertEqual(lab_proof.difference(before, set()), ["missing: Service catalog in bookstore"])


class Requests(unittest.TestCase):
    def check(self, **options):
        return lab.Check("A", {"request": "http://a/", "expect": "200", **options})

    def answers(self, *answers):
        return "".join(f"{body}\n@@{code} {exit_code}@@\n" for body, code, exit_code in answers)

    def test_what_curl_saw_in_words(self):
        self.assertEqual(lab.status("200", "0"), "200")
        self.assertEqual(lab.status("000", "28"), "no answer")
        self.assertEqual(lab.status("000", "7"), "connection refused")
        self.assertEqual(lab.status("000", "6"), "unknown name")
        self.assertEqual(lab.status("200", "28"), "200, then cut off")
        self.assertEqual(lab.status("000", "52"), "no HTTP answer (curl exit 52)")

    def test_one_answer(self):
        self.assertEqual(lab.judge(self.check(), self.answers(("ok", "200", "0"))), (True, "200"))
        self.assertEqual(lab.judge(self.check(), self.answers(("", "000", "28"))), (False, "no answer"))
        self.assertEqual(lab.judge(self.check(expect="no answer"), self.answers(("", "000", "28"))), (True, "no answer"))

    def test_a_body_must_match_too(self):
        output = self.answers(("<title>Other</title>", "200", "0"))
        passed, found = lab.judge(self.check(body="<title>Bookstore"), output)
        self.assertFalse(passed)
        self.assertIn("Other", found)

    def test_many_answers_are_counted(self):
        output = self.answers(*[("", "200", "0")] * 2, *[("", "503", "0")] * 3)
        self.assertEqual(lab.judge(self.check(expect="200 x2, 503 x3"), output), (True, "200 x2, 503 x3"))
        self.assertFalse(lab.judge(self.check(), output)[0])

    def test_different_backends_are_counted(self):
        output = self.answers(("web-1", "200", "0"), ("web-2", "200", "0"), ("web-1", "200", "0"))
        self.assertEqual(lab.judge(self.check(distinct="2"), output), (True, "200, from 2 different backends"))
        self.assertFalse(lab.judge(self.check(distinct="3"), output)[0])

    def test_no_output_is_not_a_pass(self):
        passed, found = lab.judge(self.check(), "error: pod not found")
        self.assertFalse(passed)
        self.assertIn("pod not found", found)

    def test_options_reach_curl(self):
        args = lab.curl_args(self.check(repeat="3", resolve="a:443:10.0.0.1", timeout="9"), "/tmp/ca")
        self.assertEqual(args.count("http://a/"), 3)
        for word in ("Connection: close", "a:443:10.0.0.1", "/tmp/ca", "9"):
            self.assertIn(word, args)
        self.assertNotIn("Connection: close", lab.curl_args(self.check(repeat="3", reuse="yes")))
        self.assertIn("--parallel-immediate", lab.curl_args(self.check(parallel="20")))

    def test_queries_need_no_quotes(self):
        query = r'pods -n a -l app=b -o jsonpath={range .items[*]}{.metadata.labels.a\.b}{"\n"}{end}'
        self.assertEqual(lab.query_args(query), ["pods", "-n", "a", "-l", "app=b", "-o",
                                                 r'jsonpath={range .items[*]}{.metadata.labels.a\.b}{"\n"}{end}'])
        self.assertEqual(lab.query_args("pods -n a"), ["pods", "-n", "a"])


class OutputThatIsNeverTheSameTwice(unittest.TestCase):
    def attempt(self, output, known=True, **options):
        checker = lab.Checker.__new__(lab.Checker)
        checker.probes = type("Probes", (), {"problems": {}, "place": staticmethod(lab.Probes.place)})()
        checker.fill = lambda text: text
        checker.kubectl_get = lambda query: (known, output)
        check = lab.Check("A", {"get": "--raw /x", "expect": "a trace", **options})
        return checker.attempt(check, 0)[:2]

    def test_a_get_with_a_body_searches_the_output(self):
        self.assertEqual(self.attempt("id 7 masked ****", body=r"masked \*{4}"), (True, "id 7 masked ****"))
        self.assertFalse(self.attempt("id 7 Jane", body=r"^(?!.*Jane)")[0])
        self.assertFalse(self.attempt("masked ****", known=False, body="masked")[0])

    def test_without_a_body_the_words_must_match(self):
        self.assertFalse(self.attempt("a trace and more")[0])
        self.assertTrue(self.attempt("trace a")[0])


class TheLog(unittest.TestCase):
    """It is there to explain a step that failed, and at no other time."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        patch = mock.patch.object(lab.tempfile, "tempdir", folder.name)
        patch.start()
        self.addCleanup(patch.stop)

    def progress(self, code):
        result = subprocess.CompletedProcess(["x"], code, "", "what went wrong\n")
        progress = lab.Progress("lab-start-02.03")
        self.assertEqual(list(self.folder.iterdir()), [])  # a refusal comes before the first step
        with mock.patch.object(lab, "run", lambda *_, **__: result), contextlib.redirect_stdout(io.StringIO()):
            progress.do("a step", ["x"])
        progress.done()

    def test_a_start_that_works_leaves_none(self):
        self.progress(0)
        self.assertEqual(list(self.folder.iterdir()), [])

    def test_a_failed_step_names_it(self):
        with self.assertRaises(lab.Stop) as stopped:
            self.progress(1)
        log, = self.folder.iterdir()
        self.assertIn(str(log), str(stopped.exception))
        self.assertIn("what went wrong", log.read_text(encoding="utf-8"))
        self.assertEqual(log.stat().st_mode & 0o077, 0)


class AnUnfinishedLab(unittest.TestCase):
    """What a check says when the thing it asks about is not there yet."""

    def attempt(self, answers, problems=None):
        def run(args, **_):
            found = answers.get(args[2], "")
            return subprocess.CompletedProcess(args, 0 if found else 1, found, "" if found else "Error from server (NotFound): x")

        check = lab.Check("c", {"lookup": "web.shop", "from": "shop", "expect": "{web_ip}"})
        probes = mock.Mock(problems={lab.Probes.place(check): "namespaces \"shop\" not found"} if problems else {})
        checker = lab.Checker(mock.Mock(values={"web_ip": "service web -n shop"}), {}, probes)
        with mock.patch.object(lab, "run", run):
            passed, found, shown = checker.attempt(check, 0)
        self.assertFalse(passed)
        return found, lab.expectation(shown)

    def test_the_expected_value_is_read_from_the_cluster_when_it_is_there(self):
        self.assertEqual(self.attempt({"service": "10.96.0.9"}, problems=True), ('namespaces "shop" not found', "10.96.0.9"))

    def test_and_is_named_when_it_is_not(self):
        found, expected = self.attempt({})
        self.assertEqual(expected, "the web ip")
        self.assertNotIn("{", found)


class TheGuidesOwnCluster(unittest.TestCase):
    """lab-start refuses when plain kubectl would reach something else."""

    def guard(self, current, contexts, server="https://127.0.0.1:1"):
        calls = []

        def run(args, **_):
            calls.append(args)
            if "--minify" in args:
                return subprocess.CompletedProcess(args, 0, "https://127.0.0.1:1", "")
            if args[:3] == ["kubectl", "config", "view"]:
                return subprocess.CompletedProcess(args, 0, json.dumps({
                    "current-context": current,
                    "contexts": [{"name": c, "context": {"cluster": c}} for c in contexts],
                    "clusters": [{"name": c, "cluster": {"server": server}} for c in contexts]}), "")
            return subprocess.CompletedProcess(args, 0, "", "")

        with mock.patch.object(lab, "run", run), contextlib.redirect_stdout(io.StringIO()) as out:
            lab.guard("bookstore", {}, {"bookstore", "p02-07-i"})
        return [c for c in calls if "use-context" in c], out.getvalue()

    def test_its_own_context_passes(self):
        self.assertEqual(self.guard("kind-bookstore", ["kind-bookstore"]), ([], ""))

    def test_another_context_is_refused_and_named(self):
        for current in ("production", "kind-other", "kind-bookstore-2"):
            with self.subTest(current=current), self.assertRaisesRegex(lab.Stop, f"Refusing to continue.*{current}"):
                self.guard(current, ["kind-bookstore", current])

    def test_a_context_of_the_same_name_that_points_elsewhere_is_refused(self):
        with self.assertRaisesRegex(lab.Stop, "does not point at the local"):
            self.guard("kind-bookstore", ["kind-bookstore"], server="https://203.0.113.7:6443")

    def test_no_context_or_another_of_the_guides_clusters_is_switched_with_a_word(self):
        for current in ("", "kind-p02-07-i"):
            with self.subTest(current=current):
                switched, said = self.guard(current, ["kind-bookstore", "kind-p02-07-i"])
                self.assertEqual(switched, [["kubectl", "config", "use-context", "kind-bookstore"]])
                self.assertIn("kubectl now points at kind-bookstore", said)


class TheProbePod(unittest.TestCase):
    def setUp(self):
        self.pod = yaml.safe_load((LABS / "probe.yaml").read_text(encoding="utf-8"))

    def test_it_fits_the_restricted_level(self):
        spec, container = self.pod["spec"], self.pod["spec"]["containers"][0]
        self.assertIs(spec["automountServiceAccountToken"], False)
        self.assertIs(spec["securityContext"]["runAsNonRoot"], True)
        self.assertEqual(spec["securityContext"]["seccompProfile"], {"type": "RuntimeDefault"})
        self.assertEqual(container["securityContext"], {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                                                        "capabilities": {"drop": ["ALL"]}})
        self.assertRegex(container["image"], r"@sha256:[0-9a-f]{64}$")
        self.assertIn("memory", container["resources"]["limits"])

    def test_it_never_becomes_a_backend_and_never_stays(self):
        self.assertTrue(self.pod["spec"]["readinessGates"])
        self.assertEqual(self.pod["spec"]["restartPolicy"], "Never")
        self.assertLessEqual(self.pod["spec"]["activeDeadlineSeconds"], 900)

    def test_it_is_removed_when_the_check_ends_badly(self):
        calls = []

        def run(args, **_):
            calls.append(args)
            text = json.dumps(self.pod) if "--dry-run=client" in args else ""
            return subprocess.CompletedProcess(args, 0, text, "")

        @contextlib.contextmanager
        def only(_):
            yield {}

        with mock.patch.object(lab, "run", run), mock.patch.object(lab, "only", only), \
                mock.patch.object(lab, "need"), mock.patch.object(lab, "kind_clusters", lambda: ["bookstore"]), \
                mock.patch.object(lab, "current_context", lambda: ("kind-bookstore", {})), \
                mock.patch.object(lab.time, "sleep"), \
                mock.patch.object(lab.Checker, "settle", side_effect=KeyboardInterrupt), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(KeyboardInterrupt):
            lab.check_lab("02.01")
        created = [c for c in calls if c[:2] == ["kubectl", "create"] and "--dry-run=client" not in c]
        deleted = [c for c in calls if c[:3] == ["kubectl", "delete", "pod"]]
        self.assertTrue(created)
        self.assertEqual(len(created), len(deleted))


class EveryLabFile(unittest.TestCase):
    def labs(self):
        for chapter_id in lab.lab_ids():
            with self.subTest(lab=chapter_id):
                yield lab.load(chapter_id)

    def test_every_text_still_matches_its_chapter(self):
        for one in self.labs():
            self.assertTrue((REPO / "full-guide" / one.options["chapter"]).is_file())
            self.assertEqual(one.chapter.path, lab.find_chapter(one.id))
            one.begin
            lab.ancestors(one)
            for part in lab.STEP_KEYS:
                lab.compile_steps(one, one.steps.get(part, ""))
            for name in one.files:
                self.assertTrue(list(yaml.safe_load_all(one.yaml(name))), name)

    def test_every_lab_has_checks_and_a_proof(self):
        for one in self.labs():
            self.assertTrue(one.checks)
            self.assertTrue(lab.compile_steps(one, one.proof["walk"]))
            self.assertLessEqual(set(lab.lines(one.proof["fails"])), {c.name for c in one.checks})
            self.assertTrue(one.proof["break"])
            self.assertEqual(len({c.name for c in one.checks}), len(one.checks))

    def test_every_value_in_a_check_is_defined(self):
        for one in self.labs():
            for check in one.checks:
                for text in check.options.values():
                    for name in re.findall(r"\{([a-z][a-z0-9_]*)\}", text):
                        self.assertIn(name, {*one.values, "end"}, check.name)

    def test_steps_change_nothing_outside_the_cluster(self):
        # `kubectl` lines name no cluster: the runner's kubeconfig decides.
        for one in self.labs():
            text = "\n".join(one.steps.values()) + one.proof["break"]
            self.assertNotRegex(text, r"--(context|kubeconfig|cluster)\b")

    def test_the_proof_is_a_valid_bash_script(self):
        for one in self.labs():
            result = subprocess.run(["bash", "-n"], input=lab_proof.walk_script(one), text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_every_chapter_names_both_commands(self):
        for one in self.labs():
            text = one.chapter.path.read_text(encoding="utf-8")
            for command in ("lab-start", "lab-check"):
                self.assertIn(f"`make {command} CH={one.id}`", text)

    def test_a_closed_pipe_is_not_an_error_report(self):
        result = subprocess.run(["bash", "-c", '"$0" "$1" list | true; echo "${PIPESTATUS[0]}"', sys.executable,
                                 str(LABS / "lab.py")], stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8")
        self.assertIn(result.stdout.strip(), ("0", "141"))  # 0 when it was done before the pipe closed
        self.assertEqual(result.stderr, "")

    def test_the_list_and_the_makefile(self):
        result = subprocess.run(["make", "--no-print-directory", "lab-list", f"PY={sys.executable}"], cwd=REPO, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        for chapter_id in lab.lab_ids():
            self.assertRegex(result.stdout, rf"(?m)^{re.escape(chapter_id)} ")
        result = subprocess.run(["make", "--no-print-directory", "lab-check", "CH=05.04", f"PY={sys.executable}"], cwd=REPO, text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("has no lab-start and lab-check", result.stderr)


if __name__ == "__main__":
    unittest.main()
