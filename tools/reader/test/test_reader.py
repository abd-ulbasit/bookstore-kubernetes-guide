"""Tests of the start page, the search records and the meanings in the text.

    python3 -m unittest discover -s tools/reader/test

Standard library only, no site needed. What a browser sees is tested in
*.test.mjs, on the built site.
"""

from __future__ import annotations

import collections
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
GUIDE = ROOT / "full-guide"
sys.path.insert(0, str(ROOT / "tools/reader"))

import glossary  # noqa: E402
import hours  # noqa: E402
import meanings  # noqa: E402
import records  # noqa: E402
import start_page  # noqa: E402
from sections import cut  # noqa: E402

# The headings that full-guide/README.md had before it became a start page.
# Chapters, issues and other sites link to them.
OLD_ANCHORS = """
the-bookstore-guide-kubernetes-from-zero-to-production what-this-guide-is who-its-for the-bookstore-application
target-architecture how-the-app-evolves-the-narrative how-chapters-are-structured callout-legend prerequisites
running-the-examples-locally reading-this-guide-as-a-rendered-site table-of-contents part-00-foundations
part-01-core-workloads part-02-networking part-03-config-and-storage part-04-scheduling part-05-security
part-06-production-readiness part-07-delivery part-08-day-2-operations part-09-capstone
part-10-cloud-managed-kubernetes part-11-advanced-production-patterns part-12-kubernetes-for-machine-learning
part-13-grand-capstone-bookstore-platform-v2 part-14-eks-in-production-a-z
part-15-day-to-day-production-operations appendix parts-16-and-17-outlines part-18-devsecops-in-practice
part-19-running-kubernetes-yourself part-20-services-behind-the-platform example-app-manifests how-to-use-this-guide
""".split()


def slug(heading: str) -> str:
    return re.sub(r"[\s-]+", "-", re.sub(r"[^\w\s-]", "", heading.lower())).strip("-")


class Hours(unittest.TestCase):
    def read(self, line: str) -> int | None:
        return hours.minutes(f"# Title\n\n**Estimated time:** {line}\n\n**Prerequisites:** 90 min read\n")

    def test_reading_and_hands_on_are_added(self):
        self.assertEqual(self.read("~30 min read · ~90 min hands-on"), 120)
        self.assertEqual(self.read("about 45 min read, about 15 min hands-on (the lab ran 7 min)"), 60)
        self.assertEqual(self.read("~40 min read · ~1.5 h hands-on"), 130)

    def test_half_day_and_range(self):
        self.assertEqual(self.read("~45 min read · half-day hands-on"), 285)
        self.assertEqual(self.read("about 4 to 5 hours with the exercises"), 270)

    def test_reading_only(self):
        self.assertEqual(self.read("~25 min read"), 25)

    def test_no_figure_is_none_and_not_zero(self):
        self.assertIsNone(self.read("the lab took 7 minutes on a runner"))
        self.assertIsNone(hours.minutes("# Title\n\nNo such line.\n"))


class StartPage(unittest.TestCase):
    pages = {name: (GUIDE / name).read_text(encoding="utf-8") for name in start_page.PAGES}
    page = pages["README.md"]
    sizes = start_page.sizes()

    def test_numbers_are_the_ones_of_the_chapters(self):
        for name, page in self.pages.items():
            self.assertEqual(start_page.fill(page, self.sizes), page, f"{name}: run `make start-page`")

    def test_a_changed_chapter_changes_the_page(self):
        stale = self.page.replace("chapters, about ", "chapters, about 1", 1)
        self.assertNotEqual(stale, self.page)
        self.assertEqual(start_page.fill(stale, self.sizes), self.page)

    def test_every_number_is_used(self):
        used = {slot[2] for page in self.pages.values() for slot in start_page.SLOT.finditer(page)}
        self.assertEqual(used, set(self.sizes))

    def test_no_hours_typed_by_hand(self):
        self.assertNotRegex(start_page.SLOT.sub("", self.page), r"\d+ (?:hours|chapters)\b")

    def test_hours_are_whole_and_rough(self):
        self.assertEqual([start_page.rough(hours) for hours in (1.2, 6.5, 16.5, 97.2, 223.7)], [1, 6, 15, 95, 225])

    def test_the_high_end_is_the_pace_of_appendix_g(self):
        """Appendix G is worked out by hand, so it may lag behind an edited chapter a little."""
        said = re.search(r"about ([\d.]+) hours", start_page.section(self.pages["appendix/G-mastery-path.md"], "### S9"))
        high = re.search(r"(\d+) hours", self.sizes["upper-models"])
        self.assertAlmostEqual(float(said[1]), int(high[1]), delta=10)

    def test_a_goal_has_one_figure_and_the_longer_one_is_named_apart(self):
        how = self.pages["how-to-use.md"]
        for name in ("first-app", "production", "platform", "models", "repair", "llm-platform"):
            main = int(re.search(r"about (\d+) hours", self.sizes[name])[1])
            upper = int(re.search(r"\d+", self.sizes[f"upper-{name}"])[0])
            self.assertLess(main, upper, name)
            for slot in (name, f"upper-{name}"):
                self.assertIn(f"<!-- size:{slot} -->", how, slot)
        for name, page in self.pages.items():
            self.assertNotRegex(" ".join(slot[3] for slot in start_page.SLOT.finditer(page)), r"\d to \d", name)

    def test_hours_are_added_up_exactly(self):
        """375 minutes are 6.25 hours on every Python, not 6.2500000001 on some."""
        stage = start_page.from_stage(start_page.section(self.pages["appendix/G-mastery-path.md"], "### S4"))
        chapters = hours.chapters(GUIDE)
        total = sum(hours.minutes(chapters[code].read_text(encoding="utf-8")) or 0 for code in stage)
        self.assertEqual(self.sizes["s4"], f"{total / 60:.1f}")

    def test_a_number_does_not_break_its_sentence(self):
        """A line that starts with a comment starts a block of HTML, also after half a sentence."""
        for name, page in self.pages.items():
            self.assertNotRegex(page, r"\S[^\n]*\n[ \t]*<!-- size:", name)

    def test_the_full_course_leaves_no_chapter_out(self):
        table = start_page.section(self.pages["appendix/E-learning-paths.md"], "## Path 2")
        self.assertEqual(start_page.from_table(table), [code for code in hours.chapters(GUIDE) if code < "10"])

    def test_a_path_is_read_from_its_table(self):
        text = "| 1 | [A](../01-core/02-b.md) |\nSee [C](../01-core/03-c.md)\n| 2 | [B](../02-net/01-d.md#x) |\n"
        self.assertEqual(start_page.from_table(text), ["01.02", "02.01"])

    def test_a_stage_that_miscounts_its_chapters_is_an_error(self):
        with self.assertRaises(SystemExit):
            start_page.from_stage("3 chapters, x\n\n- [12.01 A][a]\n- [12.02 B][b]\n")

    def test_old_links_into_the_page_still_work(self):
        anchors = set(re.findall(r'<a id="([^"]+)"', self.page))
        anchors |= {slug(heading) for heading in re.findall(r"^#+ (.+)$", self.page, re.M)}
        self.assertEqual([old for old in OLD_ANCHORS if old not in anchors], [])

    def test_every_part_has_its_line(self):
        parts = {path.name[:2] for path in GUIDE.glob("[0-9][0-9]-*") if path.is_dir()}
        self.assertEqual(set(re.findall(r"\*\*\[(\d\d) ", self.page)), parts)


class Search(unittest.TestCase):
    page = """<h1 id="top">02.07: The path</h1><p>Intro</p>
        <h2 id="q">A question<a class="headerlink" href="#q">P</a></h2><p>Try it.</p>
        <details><summary>Show answer</summary><p>secret-answer</p></details>
        <pre><code>kubectl get pods</code></pre><div class="mermaid">graph-text</div>
        <figure class="dg" data-search-exclude><div class="dg-view"><svg><text>graph-svg</text></svg></div>
        <details class="dg-text"><summary>Read this diagram as text</summary><ul><li>graph-line</li></ul></details></figure>"""

    def test_sections_carry_their_anchor_prose_and_code(self):
        _, top, question = cut(self.page) if not cut(self.page)[0].title else (None, *cut(self.page))
        self.assertEqual((top.title, top.prose), ("02.07: The path", "Intro"))
        self.assertEqual((question.title, question.anchor, question.prose, question.code),
                         ("A question", "q", "Try it.", "kubectl get pods"))

    def test_answers_and_diagrams_stay_out(self):
        text = records.dump(records.records("02-networking/07-x.md", "02-networking/07-x/", "Part 02", cut(self.page), []))
        self.assertNotIn("secret-answer", text)
        for word in ("graph-text", "graph-svg", "graph-line", "Read this diagram"):
            self.assertNotIn(word, text)

    def test_an_answer_in_a_list_item_stays_out(self):
        page = ("<h1>T</h1><ol><li><p>Q</p><p><details><summary>Show answer</summary></p>"
                "<p>secret-answer</p><ul><li>secret-item</li></ul></details></li><li><p>next</p></li></ol>")
        self.assertEqual(" ".join(cut(page)[0].prose.split()), "Q next")

    def test_planted_faults_stay_out(self):
        self.assertEqual(records.records("examples/services/unfamiliar/README.md", "x/", "", cut(self.page), []), [])

    def test_a_chapter_weighs_more_than_an_example_and_a_heading_more_than_text(self):
        def weights(path):
            return records.records(path, "x/", "", cut(self.page), [])[-1]["weights"]
        chapter, example = weights("02-networking/07-x.md"), weights("examples/a/README.md")
        self.assertGreater(chapter[0], chapter[1])
        self.assertGreater(chapter[1], chapter[2])
        self.assertTrue(all(ours > theirs for ours, theirs in zip(chapter, example)))

    def test_pages_about_the_guide_count_like_a_chapter_and_lists_do_not(self):
        def weight(path):
            return records.records(path, "x/", "", cut(self.page), [])[-1]["weights"][1]
        self.assertEqual(weight("how-to-use.md"), weight("02-networking/07-x.md"))
        self.assertLess(weight("contents.md"), weight("appendix/D-further-reading.md"))
        for path in records.ABOUT | records.LISTS:
            self.assertTrue((GUIDE / path).is_file(), path)

    def test_a_drill_counts_less_down_to_its_smallest_heading(self):
        page = """<h1 id="top">Appendix G</h1><p>a</p><h2 id="s">The scenarios</h2><p>b</p>
            <h3 id="one">Scenario 1</h3><p>c</p><h2 id="after">Afterwards</h2><p>d</p>"""
        top, scenarios, one, after = [
            record["weights"][1] for record in records.records("appendix/G-x.md", "x/", "", cut(page), [])]
        self.assertEqual((top, scenarios), (after, one))
        self.assertLess(one, after)

    def test_terms_carry_their_other_names(self):
        ours = table(("CNI (Container Network Interface)", "x", "a.md"), ("Cohort (Kueue)", "x", "a.md"))
        self.assertEqual(records.terms_by_page(ours, {"a.md#here": ["dial tcp"]}),
                         {"a.md": [("CNI / Container Network Interface", ""), ("Cohort (Kueue)", ""), ("dial tcp", "here")]})

    def test_every_search_term_names_a_section_that_exists(self):
        for place in records.asked_terms():
            path, _, anchor = place.partition("#")
            headings = re.findall(r"^#+ (.+)$", (GUIDE / path).read_text(encoding="utf-8"), re.M)
            self.assertTrue(not anchor or anchor in {slug(heading) for heading in headings}, place)


class Glossary(unittest.TestCase):
    entries = glossary.parse((GUIDE / glossary.SOURCE).read_text(encoding="utf-8"))

    def test_every_row_is_read_and_has_its_own_anchor(self):
        rows = re.findall(r"^\| \*\*", (GUIDE / glossary.SOURCE).read_text(encoding="utf-8"), re.M)
        self.assertEqual(len(self.entries), len(rows))
        self.assertEqual(len({entry.anchor for entry in self.entries}), len(rows))

    def test_every_term_names_a_page_that_exists(self):
        missing = [(entry.name, path) for entry in self.entries for path, _ in entry.covered
                   if not (GUIDE / path).is_file()]
        self.assertEqual(missing, [])
        self.assertEqual([entry.name for entry in self.entries if not entry.covered], [])

    def test_a_row_in_another_shape_is_an_error(self):
        with self.assertRaisesRegex(ValueError, "B-glossary.md:2"):
            glossary.parse("| Term | Definition | Covered in |\n| Pod | no bold | [x](y.md) |\n")

    def test_markdown_of_a_definition(self):
        self.assertEqual(
            glossary.to_html("**A** `<b>` *not* [02.07](../02-networking/07-x.md#y) a < b", "../../"),
            '<strong>A</strong> <code>&lt;b&gt;</code> <em>not</em> '
            '<a href="../../02-networking/07-x/#y">02.07</a> a &lt; b')


def table(*rows: str) -> list[glossary.Entry]:
    return glossary.parse("\n".join(f"| **{term}** | {text} | [x](../{path}) |" for term, text, path in rows))


class Meanings(unittest.TestCase):
    entries = table(
        ("Service", "A stable address.", "02-networking/02-services.md"),
        ("Pod", "The smallest unit.", "01-core/01-pods.md"),
        ("Taint", "A mark on a node.", "04-scheduling/02-x.md"),
        ("NetworkPolicy", "A firewall.", "02-networking/06-x.md"),
        ("CNI (Container Network Interface)", "Wires Pods.", "02-networking/01-x.md"),
        ("Cohort (Kueue)", "Queues that lend.", "12-ml/16-x.md"),
        ("`kubectl debug` / ephemeral container", "A guest.", "08-day-2/03-x.md"),
        ("Cluster", "All of it.", "00-foundations/03-x.md"),
        ("cordon / drain", "Empty a node.", "08-day-2/01-x.md"),
        ("Service mesh", "Proxies.", "11-advanced/04-x.md"),
        ("NetworkPolicy", "The same, again.", "05-security/07-x.md"),
    )
    book = meanings.Book(entries)

    def marked(self, html: str, path: str = "07-delivery/01-x.md") -> list[str]:
        uses = meanings.choose(meanings.scan(html, path, self.book), collections.Counter())
        return [html[use.start:use.end] for use in uses]

    def test_the_first_use_only(self):
        self.assertEqual(self.marked("<p>Its NetworkPolicy and a NetworkPolicy.</p><h2>A</h2><p>NetworkPolicy</p>"),
                         ["NetworkPolicy"])

    def test_aliases_plurals_and_line_breaks(self):
        self.assertEqual(self.marked("<p>Two NetworkPolicies.</p>"), ["NetworkPolicies"])
        self.assertEqual(self.marked("<p>The Container Network\nInterface.</p>"), ["Container Network\nInterface"])
        self.assertEqual(self.marked("<p>Some ephemeral\ncontainers.</p>"), ["ephemeral\ncontainers"])

    def test_ordinary_words_are_not_terms(self):
        for text in ("the service is a node", "Service is good.", "Good. Service is good.", "a taint on his name",
                     "the Azure Service", "the cluster", "a Service Desk", "services"):
            self.assertEqual(self.marked(f"<p>{text}</p>"), [], text)
        self.assertEqual(self.marked("<p>behind the Service it has</p>"), ["Service"])

    def test_a_word_with_two_meanings_needs_the_right_company(self):
        self.assertEqual(self.marked("<p>Then drain the <code>node</code>.</p>"), ["drain"])
        self.assertEqual(self.marked("<p>Then drain the queue.</p>"), [])
        self.assertEqual(self.marked("<p>Then drain the queue.</p><p>A node.</p>"), [], "another paragraph")

    def test_words_of_the_guide_with_another_meaning(self):
        """Sentences like those in the chapters, with the real glossary."""
        book = meanings.Book(Glossary.entries)
        for text, wanted in (
            ("a kubelet may not change labels on its own Node.", ["Node"]),
            ("a check of a signature on a local Node 26 run", []),
            ("ship arm64 builds (Go, Java, Python, Node, Rust)", []),
            ("the portal is a Node app with a database", []),
            ("run two replicas with leader election", ["leader election"]),
            ("etcd needs a quorum for leader election", []),
            ("in ARP mode, leader election picks the holder of the VIP", []),
            ("every workload starts at default-deny", ["default-deny"]),
            ("the 403 is the default-deny behaviour of Istio", []),
            ("the lab waits for the migration Job", ["Job"]),
            ("the build is written in Job DSL", []),
            ("PyTorch has an NCCL flight recorder", []),
            ("in Go the flight recorder keeps the end of the execution trace", ["flight recorder"]),
            ("They repeat. Tracing two more changes builds the pattern", []),
            ("isolated by the Linux kernel (namespaces and cgroups)", []),
            ("S3 bucket names share a global namespace", []),
            ("an autoscaling group of virtual machines", []),
            ("the Cilium BGP control plane", []),
        ):
            found = meanings.scan(f"<p>{text}</p>", "00-x/99-x.md", book)
            words = [text[use.start - 3:use.end - 3] for use in found]
            wrong = {"Node", "leader election", "default-deny", "Job", "flight recorder", "Tracing", "namespaces",
                     "namespace", "autoscaling", "control plane"}
            self.assertEqual([word for word in words if word in wrong - set(wanted) or word in wanted], wanted, text)

    def test_part_of_a_word_or_a_path_is_not_a_term(self):
        for text in ("PodSpec", "a/Pod/b", "my-Pod", "Pod-x", "CNIs2", "--CNI=x"):
            self.assertEqual(self.marked(f"<p>use {text} here</p>"), [], text)

    def test_the_longest_term_wins(self):
        self.assertEqual(self.marked("<p>Use a service mesh here.</p>"), ["service mesh"])

    def test_a_term_that_needs_its_context(self):
        self.assertEqual(self.marked("<p>Every Cohort is a group.</p>"), [])
        self.assertEqual(self.marked("<p>Every Cohort in Kueue.</p>"), ["Cohort"])

    def test_places_that_stay_unmarked(self):
        for html in ("<h2>The CNI</h2>", '<p><a href="x">the CNI</a></p>', "<p><code>CNI</code></p>",
                     "<pre><code>CNI</code></pre>", "<table><tr><th>CNI</th></tr><tr><td>CNI</td></tr></table>",
                     '<div class="mermaid">CNI</div>', "<svg><text>CNI</text></svg>", "<figure><p>CNI</p></figure>",
                     '<figure class="dg" data-search-exclude><div class="dg-view"><svg><path d="M0 0"/><text>CNI</text></svg></div>'
                     '<details class="dg-text"><summary>CNI</summary><ul><li>CNI to a CNI</li></ul></details></figure>',
                     "<details><summary>CNI</summary><p>CNI</p></details>", '<p class="admonition-title">CNI</p>',
                     '<h2>Test your understanding</h2><ol><li><p>What does a CNI do?</p></li></ol><h3>CNI</h3><p>CNI</p>'):
            self.assertEqual(self.marked(html), [], html)

    def test_an_answer_in_a_list_item_stays_unmarked(self):
        self.assertEqual(self.marked("<ol><li><p>Q</p><p><details><summary>Show answer</summary></p>"
                                     "<p>A CNI.</p></details></li></ol>"), [])

    def test_marks_go_on_after_them(self):
        self.assertEqual(self.marked("<table><tr><td>CNI</td><td>a CNI</td></tr></table>"), ["CNI"])
        self.assertEqual(self.marked("<h2>Test your understanding</h2><p>CNI</p><h2>Next</h2><p>a CNI</p>"), ["CNI"])

    def test_not_in_the_chapter_that_explains_the_term(self):
        text = "<p>Pick a CNI and write a NetworkPolicy.</p>"
        self.assertEqual(self.marked(text, "02-networking/01-x.md"), ["NetworkPolicy"])
        self.assertEqual(self.marked(text, "05-security/07-x.md"), ["CNI"], "a second row covers it")
        self.assertEqual(self.marked("<h1>The CNI</h1>" + text), ["NetworkPolicy"])
        self.assertEqual(self.marked(text + "<ul><li><strong>CNI.</strong> The plugin that</li></ul>"), ["NetworkPolicy"])

    def test_an_answer_does_not_explain_a_term_for_the_chapter(self):
        text = ("<p>Pick a CNI.</p><details><summary>Show answer</summary>"
                "<p><strong>CNI</strong> wires Pods.</p></details>")
        self.assertEqual(self.marked(text), ["CNI"])

    def test_a_section_takes_only_so_many_and_the_rare_ones_first(self):
        html = "<p>A Pod, a CNI, a NetworkPolicy, an ephemeral container.</p><h2>B</h2><p>One Pod and a CNI.</p>"
        common = collections.Counter({self.entries[1]: 190})
        uses = meanings.choose(meanings.scan(html, "x.md", self.book), common)
        self.assertEqual([html[use.start:use.end] for use in uses],
                         ["CNI", "NetworkPolicy", "ephemeral container", "Pod"])
        self.assertEqual([use.section for use in uses], [0, 0, 0, 1])
        self.assertEqual(meanings.PER_SECTION, 3)

    def test_a_mark_is_a_link_with_a_description(self):
        html = "<p>Use a CNI here.</p>"
        names = {"02-networking/01-x.md": "02.01 The networking model"}
        out = meanings.mark(html, meanings.scan(html, "x.md", self.book), "../../", names)
        self.assertIn('<a class="meaning" href="../../appendix/B-glossary/#term-cni-container-network-interface" '
                      'aria-describedby="meaning-cni-container-network-interface">CNI</a>', out)
        self.assertIn('<p id="meaning-cni-container-network-interface">Wires Pods.</p>', out)
        self.assertIn('<a href="../../02-networking/01-x/">02.01 The networking model</a>', out)
        self.assertIn('<div id="meanings" hidden>', out)
        self.assertNotIn("A firewall.", out, "a page carries only the definitions it uses")
        self.assertEqual(meanings.mark("<p>x</p>", [], "", {}), "<p>x</p>")

    def test_the_rest_of_the_page_is_not_changed(self):
        html = "<p>Use a CNI &amp; <!-- CNI --> 1 < 2, a Pod.</p>"
        names = collections.defaultdict(str)
        out = meanings.mark(html, meanings.scan(html, "x.md", self.book), "", names)
        text = out.split('\n<div id="meanings"')[0]
        self.assertEqual(re.sub(r'<a class="meaning"[^>]*>(.*?)</a>', r"\1", text), html)

    def test_rows_of_the_glossary_get_their_anchor(self):
        row = "<tr>\n<td><strong>{}</strong></td></tr>"
        page = "".join(row.format(entry.term) for entry in self.entries)
        out = meanings.anchor_rows(page, self.entries)
        self.assertIn('<tr id="term-pod">\n<td><strong>Pod</strong>', out)
        with self.assertRaises(ValueError):
            meanings.anchor_rows(page + row.format("Extra"), self.entries)

    def test_words_of_the_rules_are_in_the_glossary(self):
        """A rule for a word that Appendix B no longer has is dead."""
        names = {name.lower() for entry in Glossary.entries for name, _ in meanings.writings(entry.name)}
        for rules in (meanings.EVERYDAY, meanings.SMALL_TOO, meanings.NEVER, meanings.SENSE):
            self.assertEqual(sorted(set(rules) - names), [])


if __name__ == "__main__":
    unittest.main()
