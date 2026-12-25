"""Tests of the short view: the checker, the page it makes and the MkDocs hook.

    python3 -m unittest discover -s tools/essentials/test

Needs what `make install` installs (the last classes render Markdown and build
small sites). What a browser does with a page is in *.test.mjs.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/essentials"))
sys.path.insert(0, str(ROOT / "tools/reader"))

import check  # noqa: E402
import glossary  # noqa: E402
import hours  # noqa: E402
import meanings  # noqa: E402
import view  # noqa: E402


def heading(level: int, ident: str, title: str | None = None) -> str:
    title = title or ident.replace("-", " ").title()
    return f'<h{level} id="{ident}">{title}<a class="headerlink" href="#{ident}">&para;</a></h{level}>\n'


def words(count: int) -> str:
    return "<p>" + " ".join(["word"] * count) + "</p>\n"


def code(word: str, lines: int) -> str:
    text = "\n".join(f"{word} {n}" for n in range(1, lines + 1))
    return f'<div class="highlight"><pre><span></span><code>{text}\n</code></pre></div>\n'


CHAPTER = (heading(1, "title") + words(100)
           + heading(2, "kept") + '<p><a href="#deep">a link</a> <a href="#kept">another</a></p>\n' + words(200)
           + heading(2, "extra") + words(300) + heading(3, "deep") + words(100)
           + heading(2, "test-your-understanding", "Test your understanding") + "<ol><li>Why?</li></ol>\n"
           + heading(2, "further-reading") + words(50)
           + '<div class="footnote"><ol><li>a note</li></ol></div>\n')


def entry(*folds: str, **more) -> dict:
    return {"fold": [{"id": fold, "why": "later"} for fold in folds], **more}


def fenced(language: str, word: str, lines: int) -> str:
    """The Markdown of such a block, in a list item as chapters often have it."""
    return f"  ```{language}\n" + "".join(f"  {word} {n}\n" for n in range(1, lines + 1)) + "  ```\n"


def built(html: str, data: dict, minutes: int | None = 30, markdown: str = "") -> str:
    return view.build(html, data, markdown, minutes, "02-x/01-y/", "../../javascripts/essentials.js")


class Outline(unittest.TestCase):
    def test_a_section_ends_at_the_same_or_a_higher_level_and_before_footnotes(self):
        headings, end = view.outline(CHAPTER)
        regions = {h.id: CHAPTER[h.end:after] for h, after in view.regions(headings, end, {"extra", "further-reading"})}
        self.assertIn('id="deep"', regions["extra"])
        self.assertNotIn("test-your-understanding", regions["extra"])
        self.assertNotIn("footnote", regions["further-reading"])

    def test_a_heading_in_a_box_is_not_top_level_and_a_loose_sign_is_text(self):
        html = ("<details><summary>a</summary>\nbelow < 5 and it's fine\n<p>x</details>\n" + heading(2, "after")
                + "<blockquote>\n" + heading(2, "quoted") + "</blockquote>")
        self.assertEqual([(h.id, h.top) for h in view.outline(html)[0]], [("after", True), ("quoted", False)])


class Page(unittest.TestCase):
    def test_nothing_is_removed(self):
        page = built(CHAPTER, entry("extra", "further-reading"))
        stripped = re.sub(r'<script.*?</script>|<div class="es-switch.*?</div>\n<p class="es-line.*?</p>|<span class="es-mark.*?</span></span>'
                          r'|\n<div class="es-body"[^>]*>|</div><!--es-->\n?| class="es-(?:fold|to)"', "", page, flags=re.S)
        self.assertEqual(stripped.split(), CHAPTER.split())

    def test_closed_sections_are_wrapped_and_the_switch_shows_both_times(self):
        page = built(CHAPTER, entry("extra", "further-reading"))
        self.assertEqual(page.count('<div class="es-body"'), 2)
        self.assertEqual(page.count(view.CLOSING), 2)
        self.assertIn('<h2 id="extra" class="es-fold">', page)
        self.assertLess(page.index("</h1>"), page.index('class="es-switch'))
        self.assertLess(page.index('class="es-switch'), page.index("<p>word"))
        self.assertIn("about 30 min to read", page)
        self.assertIn(">about 10 min<", page)                       # 4 of 10 words stay
        self.assertIn("2 sections are closed", page)
        self.assertNotIn(' id="es-', page)                          # essentials.js names them: no new anchors

    def test_without_a_reading_time_no_minutes_are_shown(self):
        self.assertNotIn("min", re.search(r'<div class="es-switch.*?</div>', built(CHAPTER, entry("extra"), None), re.S)[0])

    def test_minutes_are_fives_and_never_more_than_the_full_figure(self):
        self.assertEqual([view.rounded(*case) for case in ((31.5, 45), (32.5, 45), (1, 20), (11.6, 12))],
                         [30, 35, 5, 10])

    def test_under_a_tenth_there_is_no_switch_and_nothing_closes(self):
        small = heading(1, "title") + words(2000) + heading(2, "aside") + words(10)
        self.assertEqual(built(small, entry("aside")), small)
        self.assertEqual(built(CHAPTER, entry()), CHAPTER)

    def test_a_link_into_a_closed_section_is_marked(self):
        page = built(CHAPTER, entry("extra"))
        self.assertIn('<a href="#deep" class="es-to">a link<span class="es-mark es-added" title=', page)
        self.assertIn('<a href="#kept">another</a>', page)
        self.assertEqual(view.leads_to("#x", "a/b/"), "x")
        self.assertEqual(view.leads_to("../b/#x", "a/b/"), "x")
        self.assertEqual(view.leads_to("../c/#x", "a/b/"), "")
        self.assertEqual(view.leads_to("https://example.com/#x", "a/b/"), "")

    def test_the_self_test_line_and_a_note(self):
        page = built(CHAPTER, entry("extra", self_test=[{"questions": "5, 6 and 8", "needs": ["extra", "deep"]},
                                                       {"questions": "9", "needs": ["deep"]}],
                                    notes=[{"at": "extra", "text": "Skip it & use `kubectl`."}]))
        self.assertIn('Closed here: questions 5, 6 and 8 need <a href="#extra">Extra</a> and <a href="#deep">Deep</a>; '
                      'question 9 needs <a href="#deep">Deep</a>.</p>', page)
        self.assertLess(page.index('id="test-your-understanding"'), page.index("es-selftest"))
        self.assertLess(page.index("es-selftest"), page.index("Why?"))
        note = page.index("Skip it &amp; use <code>kubectl</code>.")
        self.assertLess(page.index('id="extra"'), note)
        self.assertLess(note, page.index('data-es="extra"'))        # outside the closed part, so it is read

    def test_equal_figures_are_not_shown_twice(self):
        self.assertIn("a little under 10 min", view.switch(1, 10, 0.8))
        self.assertIn(">about 10 min<", view.switch(1, 10, 0.99))
        self.assertIn(">about 25 min<", view.switch(1, 30, 0.8))

    def test_questions_keep_their_numbers_over_answers(self):
        question = "<ol>\n<li>Why?</li>\n</ol>\n<details><ol><li>inside</li></ol></details>\n"
        html = CHAPTER.replace("<ol><li>Why?</li></ol>\n", question * 3)
        markdown = "## Test your understanding\n\n1. Why?\n\n2. Why?\n\n```\n9. no\n```\n\n3. Why?\n"
        data = entry("extra", self_test=[{"questions": "3", "needs": ["extra"]}])
        self.assertEqual(re.findall(r'<ol data-es-from="(\d+)"', built(html, data, markdown=markdown)), ["2", "3"])
        self.assertNotIn("data-es-from", built(html, data, markdown=markdown + "4. one more\n"))
        self.assertNotIn("data-es-from", built(html, entry("extra"), markdown=markdown))

    def test_long_blocks_keep_their_text_and_get_a_button(self):
        html = CHAPTER + code("run", 18) + code("go", 19) + code("key", 14) + code("out", 15)
        page = built(html, entry("extra"), markdown=fenced("bash", "run", 18) + fenced("sh", "go", 19)
                     + fenced("yaml", "key", 14) + fenced("", "out", 15))
        self.assertEqual(re.findall(r'es-long" style="--es-lines:(\d+)">', page), ["14", "10"])
        self.assertEqual(re.findall(r"Show all (\d+) lines", page), ["19", "15"])
        for number in range(1, 20):
            self.assertIn(f"go {number}\n", page)

    def test_commands_are_known_by_their_fence(self):
        markdown = "```bash\nkubectl get pods\n```\n\n> ```{ .sh title='x' }\n> echo a\n> ```\n\n```yaml\nsh: 1\n```\n"
        self.assertEqual(view.commands(markdown), {"kubectlgetpods", "echoa"})

    def test_headings_lose_how_their_drawing_was_written(self):
        for title in ("The path (Mermaid)", "The path (ASCII)", "The path (Mermaid, sequence)",
                      "The path (Mermaid sequence)"):
            self.assertEqual(view.DRAWN_IN_HEADING.sub("", heading(2, "a", title)), heading(2, "a", "The path"))
        for title in ("Why (Mermaid): the data flow", "Kinds of text (ASCII art)"):
            self.assertEqual(view.DRAWN_IN_HEADING.sub("", heading(2, "a", title)), heading(2, "a", title))


class Times(unittest.TestCase):
    def test_reading_minutes_only(self):
        self.assertEqual(hours.reading("**Estimated time:** ~45 min read · half-day hands-on\n"), 45)
        self.assertIsNone(hours.reading("**Estimated time:** about 4 to 5 hours with the exercises\n"))
        self.assertIsNone(hours.reading("no line\n"))


class Marks(unittest.TestCase):
    """A term marked in a closed section is marked again in the text that stays."""

    def setUp(self):
        self.entries = glossary.parse((ROOT / "full-guide" / glossary.SOURCE).read_text(encoding="utf-8"))
        self.book = meanings.Book(self.entries)

    def page(self, first: str, then: str) -> str:
        return ('<h1 id="t">T</h1>\n<h2 id="a">A</h2>\n<div class="es-body" data-es="a">\n'
                f"<p>{first}</p>\n</div><!--es-->\n<h2 id=\"b\">B</h2>\n<p>{then}</p>\n")

    def marks(self, html: str):
        uses = meanings.scan(html, "01-x/01-y.md", self.book)
        chosen = meanings.choose(uses, {use.entry: 1 for use in uses})
        return chosen, meanings.again(uses, chosen)

    def test_the_first_use_in_kept_text_is_marked_too(self):
        chosen, extra = self.marks(self.page("A kubelet here.", "The kubelet there."))
        self.assertEqual([(use.entry.name, use.closed) for use in chosen], [("kubelet", True)])
        self.assertEqual([(use.entry.name, use.closed) for use in extra], [("kubelet", False)])
        html = self.page("A kubelet here.", "The kubelet there.")
        out = meanings.mark(html, chosen, "../", {path: path for use in chosen for path, _ in use.entry.covered}, extra)
        self.assertEqual(out.count('<a class="meaning" href='), 1)          # the full view has what it had
        self.assertEqual(out.count('<a class="es-meaning" data-href='), 1)
        self.assertEqual(out.count('<div class="meaning-card">'), 1)

    def test_a_full_heading_does_not_hold_the_second_mark_back(self):
        entries = self.entries[:4]
        lost = meanings.Use(0, 1, 1, entries[0], True)
        others = [meanings.Use(10 + n, 11 + n, 2, entry) for n, entry in enumerate(entries[1:])]
        later = meanings.Use(20, 21, 2, entries[0])
        self.assertEqual(meanings.again([lost, *others, later], [lost, *others]), [later])

    def test_no_second_mark_where_the_first_stays(self):
        self.assertEqual(self.marks("<p>A kubelet.</p>\n" + self.page("x", "The kubelet."))[1], [])


class Checker(unittest.TestCase):
    MARKDOWN = ("# Title\n\n## Setup\n\n### Detail\n\ntext\n\n## Test your understanding\n\n1. Why?\n\n"
                "> ## Quoted\n\n## Setup\n")

    @classmethod
    def setUpClass(cls):
        cls.html = check.renderer()(cls.MARKDOWN)

    def said(self, data: dict) -> str:
        return "\n".join(check.entry_problems("data/01.json", "01-x/01-y.md", data, self.html))

    def test_a_good_entry(self):
        good = entry("setup", "setup_1", self_test=[{"questions": "1", "needs": ["detail"]}],
                     notes=[{"at": "setup", "text": "x"}], note="for authors")
        self.assertEqual(check.shape(good), [])
        self.assertEqual(self.said(good), "")

    def test_what_fails(self):
        self.assertIn('no heading has the id "set-up" (in "fold"); if the heading was renamed, write "setup"',
                      self.said(entry("set-up")))
        self.assertIn('"detail" is inside the folded section "setup"', self.said(entry("setup", "detail")))
        self.assertIn("the chapter's title", self.said(entry("title")))
        self.assertIn("inside a quote", self.said(entry("quoted")))
        self.assertIn("folded twice", self.said(entry("setup", "setup")))
        self.assertIn('(in "needs")', self.said(entry(self_test=[{"questions": "1", "needs": ["gone"]}])))
        self.assertIn('(in "at")', self.said(entry(notes=[{"at": "gone", "text": "x"}])))
        self.assertIn('"detail" stays open', self.said(entry(self_test=[{"questions": "1", "needs": ["detail"]}])))
        self.assertIn('would be hidden; write it at "setup"',
                      self.said(entry("setup", notes=[{"at": "detail", "text": "x"}])))
        for line in self.said(entry("gone", "title")).splitlines():
            self.assertTrue(line.startswith("data/01.json: 01-x/01-y.md: "), line)

    def test_a_chapter_twice_in_one_file_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "01.json").write_text('{"01-x/01-y.md": {"fold": []}, "01-x/01-y.md": {"fold": []}}')
            self.assertIn('"01-x/01-y.md" is there twice', check.load(Path(folder))[1][0])

    def test_the_form_of_an_entry(self):
        for wrong in ([], {}, {"fold": [], "selftest": []}, {"fold": [{"id": "a"}]}, {"fold": "a"},
                      {"fold": [], "notes": [{"at": "a", "text": ""}]},
                      {"fold": [], "self_test": [{"questions": "1", "needs": [1]}]}):
            self.assertTrue(check.shape(wrong), wrong)

    def test_every_chapter_has_an_entry_in_the_file_of_its_part(self):
        with tempfile.TemporaryDirectory() as folder:
            data = Path(folder)
            (data / "01.json").write_text(json.dumps({"01-x/01-y.md": entry(), "02-z/01-a.md": entry()}))
            (data / "03.json").write_text("{")
            entries, problems = check.load(data)
            problems += check.coverage(entries, ["01-x/01-y.md", "01-x/02-new.md"])
        said = "\n".join(problems)
        self.assertIn("move this entry to 02.json", said)
        self.assertIn("03.json: fix the JSON", said)
        self.assertIn('01-x/02-new.md: add an entry', said)
        self.assertIn("02-z/01-a.md: no such chapter", said)
        self.assertEqual([line for line in problems if "\n" in line], [])

    def test_a_chapter_by_its_number_or_path(self):
        chapters = ["02-networking/02-services.md"]
        for name in ("02.02", chapters[0], f"full-guide/{chapters[0]}"):
            self.assertEqual(check.find(name, chapters), chapters[0])


class Hook(unittest.TestCase):
    """A small real site."""

    SETTINGS = ("site_name: x\ntheme: {name: material, font: false}\nplugins: [search]\n"
                "markdown_extensions:\n  - pymdownx.superfences\n"
                f"  - toc: {{permalink: true}}\nhooks: [{ROOT / 'tools/essentials/hook.py'}]\n")
    PAGE = ("# 01: A chapter\n\n**Estimated time:** ~20 min read\n\n## Keep (Mermaid)\n\n" + "word " * 100
            + "\n\n## Later (ASCII)\n\n" + "word " * 300 + "\n\n```bash\n" + "true\n" * 30 + "```\n")

    def build(self, data: dict) -> tuple[subprocess.CompletedProcess, str]:
        with tempfile.TemporaryDirectory() as folder:
            top = Path(folder)
            (top / "docs/01-part").mkdir(parents=True)
            (top / "data").mkdir()
            (top / "docs/index.md").write_text("# Start\n")
            (top / "docs/01-part/01-chapter.md").write_text(self.PAGE)
            (top / "data/01.json").write_text(json.dumps(data))
            (top / "mkdocs.yml").write_text(self.SETTINGS)
            run = subprocess.run([sys.executable, "-m", "mkdocs", "build", "--strict", "-f", str(top / "mkdocs.yml")],
                                 capture_output=True, text=True, check=False,
                                 env={**os.environ, "ESSENTIALS_DATA": str(top / "data"), "NO_MKDOCS_2_WARNING": "1"})
            page = top / "site/01-part/01-chapter/index.html"
            return run, page.read_text(encoding="utf-8") if page.exists() else ""

    def test_a_chapter_gets_the_switch_and_headings_lose_their_ending(self):
        run, page = self.build({"01-part/01-chapter.md": entry("later-ascii")})
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn('<h2 id="later-ascii" class="es-fold">Later<a', page)
        self.assertIn('<h2 id="keep-mermaid">Keep<a', page)                     # the anchor stays
        self.assertNotIn("(Mermaid)", page)
        self.assertNotIn("(ASCII)", page)                                       # nor in the table of contents
        self.assertIn("about 20 min to read", page)
        self.assertIn("Show all 30 lines", page)
        self.assertIn('src="../../javascripts/essentials.js"', page)

    def test_broken_data_fails_the_build_and_says_every_fault(self):
        run, _ = self.build({"01-part/01-chapter.md": entry("gone"), "01-part/02-none.md": entry()})
        self.assertNotEqual(run.returncode, 0)
        self.assertIn('no heading has the id "gone"', run.stderr)
        self.assertIn("01-part/02-none.md: no such chapter", run.stderr)

    def test_a_chapter_without_an_entry_fails_the_build(self):
        run, _ = self.build({})
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("01-part/01-chapter.md: add an entry", run.stderr)


if __name__ == "__main__":
    unittest.main()
