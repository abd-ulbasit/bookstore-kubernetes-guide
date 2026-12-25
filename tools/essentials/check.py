"""Check data/NN.json against the chapters: which sections the short view closes.

    python3 tools/essentials/check.py                     check everything
    python3 tools/essentials/check.py --headings 02.02    a chapter's headings and their ids
    python3 tools/essentials/check.py --report            what each chapter's short view saves

It renders the chapters with the Markdown settings of mkdocs.yml, so an id here
is the anchor on the site. No site is built. The MkDocs hook runs the same
rules on the pages it builds. It needs what `make install` installs.
"""

from __future__ import annotations

import argparse
import difflib
import importlib.util
import json
import os
import re
import sys
from pathlib import Path

import view

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
GUIDE = ROOT / "full-guide"
CHAPTER = re.compile(r"^(\d\d)-[^/]+/(\d\d)-[^/]+\.md$")
KEYS = {"fold", "self_test", "notes", "note"}
SHAPES = {"fold": {"id": str, "why": str}, "self_test": {"questions": str, "needs": list},
          "notes": {"at": str, "text": str}}


def data_dir() -> Path:
    return Path(os.environ.get("ESSENTIALS_DATA", HERE / "data"))


def shown(path: Path) -> str:
    return path.relative_to(ROOT).as_posix() if path.is_relative_to(ROOT) else str(path)


def chapters_in(guide: Path) -> list[str]:
    paths = (path.relative_to(guide).as_posix() for path in guide.glob("*/*.md"))
    return sorted(path for path in paths if CHAPTER.match(path))


def shape(entry) -> list[str]:
    """What is wrong with the form of one chapter's entry."""
    if not isinstance(entry, dict):
        return ['the entry must be {"fold": [...]}']
    out = [f'"{key}" is not a key; use fold, self_test, notes or note' for key in sorted(set(entry) - KEYS)]
    if "fold" not in entry:
        out.append('add "fold": [] with the sections that close (an empty list closes none)')
    for key, fields in SHAPES.items():
        items = entry.get(key, [])
        wanted = ", ".join(f'"{name}"' for name in fields)
        if not isinstance(items, list):
            out.append(f'"{key}" must be a list')
            continue
        for item in items:
            good = (isinstance(item, dict) and set(item) == set(fields)
                    and all(isinstance(item[name], kind) and item[name] for name, kind in fields.items()))
            if good and key == "self_test":
                good = all(isinstance(need, str) for need in item["needs"])
            if not good:
                out.append(f'every item of "{key}" needs {wanted}, none empty: {json.dumps(item)}')
    return out


def once(pairs: list[tuple[str, object]]) -> dict:
    """A JSON object; Python would keep only the last of two equal keys."""
    keys = [key for key, _ in pairs]
    twice = sorted({key for key in keys if keys.count(key) > 1})
    if twice:
        raise ValueError(f'"{twice[0]}" is there twice; keep one')
    return dict(pairs)


def load(folder: Path | None = None) -> tuple[dict[str, tuple[str, dict]], list[str]]:
    """{chapter: (data file, entry)} of every data file, and what is wrong."""
    entries: dict[str, tuple[str, dict]] = {}
    problems = []
    for file in sorted((folder or data_dir()).glob("*.json")):
        where = shown(file)
        try:
            data = json.loads(file.read_text(encoding="utf-8"), object_pairs_hook=once)
            if not isinstance(data, dict):
                raise ValueError("not an object of chapters")
        except ValueError as error:
            problems.append(f"{where}: fix the JSON: {error}")
            continue
        for chapter, entry in data.items():
            found = shape(entry)
            if chapter[:2] != file.stem:
                found.append(f"move this entry to {chapter[:2]}.json, the file of its Part")
            if chapter in entries:
                found.append(f"it is in {entries[chapter][0]} too; keep one entry")
            problems += [f"{where}: {chapter}: {text}" for text in found]
            if not found:
                entries[chapter] = (where, entry)
            else:
                entries.setdefault(chapter, (where, {"fold": []}))
    return entries, problems


def coverage(entries: dict[str, tuple[str, dict]], chapters: list[str]) -> list[str]:
    """Every chapter has an entry, and every entry a chapter."""
    out = [f'{chapter}: add an entry to {shown(data_dir() / f"{chapter[:2]}.json")}, at least {{"fold": []}} '
           "(CONTRIBUTING.md, the short view)" for chapter in chapters if chapter not in entries]
    out += [f"{entries[chapter][0]}: {chapter}: no such chapter; rename the key to the new path, or delete it"
            for chapter in sorted(set(entries) - set(chapters))]
    return out


def entry_problems(where: str, chapter: str, entry: dict, html: str) -> list[str]:
    """The ids of one entry against the headings of its rendered chapter."""
    headings, end = view.outline(html)
    by_id = {heading.id: heading for heading in headings if heading.id}
    out = []

    def say(text: str) -> None:
        out.append(f"{where}: {chapter}: {text}")

    def known(ident: str, key: str) -> bool:
        if ident in by_id:
            return True
        close = difflib.get_close_matches(ident, by_id, n=1)
        say(f'no heading has the id "{ident}" (in "{key}"); '
            + (f'if the heading was renamed, write "{close[0]}"' if close else
               f"take one from `make essentials-check CH={chapter}`"))
        return False

    folds = []
    for fold in entry["fold"]:
        ident = fold["id"]
        if not known(ident, "fold"):
            continue
        if ident in folds:
            say(f'"{ident}" is folded twice; delete one')
        elif by_id[ident].level == 1:
            say(f'"{ident}" is the chapter\'s title, which cannot close; delete it from "fold"')
        elif not by_id[ident].top:
            say(f'"{ident}" is inside a quote, a list or a box; fold the section around it')
        else:
            folds.append(ident)
    closed = view.regions(headings, end, set(folds))
    for outer, after in closed:
        for ident in folds:
            if outer.start < by_id[ident].start < after:
                say(f'"{ident}" is inside the folded section "{outer.id}"; delete one of the two from "fold"')

    def around(ident: str) -> str:
        """The folded section that hides this heading, "" if none does."""
        return next((outer.id for outer, after in closed if outer.start < by_id[ident].start < after), "")

    for test in entry.get("self_test", []):
        for need in test["needs"]:
            if known(need, "needs") and need not in folds and not around(need):
                say(f'"{need}" stays open in the short view; delete it from "needs"')
        if not any(view.SELF_TEST.match(heading.title) for heading in headings):
            say('"self_test" needs a "Test your understanding" heading; delete it or add the heading')
    for note in entry.get("notes", []):
        if known(note["at"], "at") and around(note["at"]):
            say(f'the note at "{note["at"]}" would be hidden; write it at "{around(note["at"])}"')
    return out


def drawings():
    """What tools/diagrams/hook.py puts in a page for a Mermaid block, when
    `make diagrams` has drawn them. Without the drawings a report is rougher."""
    spec = importlib.util.spec_from_file_location("diagrams_hook", ROOT / "tools/diagrams/hook.py")
    hook = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(hook)
    return hook.figure if (hook.CACHE / "index.json").exists() else None


def renderer(measuring: bool = False):
    """The chapters as MkDocs renders them, without building a site. Only to
    measure them do code and drawings have to look as on the site; ids are the
    same either way, and the check is several times faster without."""
    import markdown
    from mkdocs.utils import yaml_load

    with open(ROOT / "mkdocs.yml", "rb") as file:
        listed = yaml_load(file)["markdown_extensions"]
    names, settings = ["toc", "tables", "fenced_code"], {}        # MkDocs adds these three itself
    for item in listed:
        name, options = next(iter(item.items())) if isinstance(item, dict) else (item, None)
        names.append(name)
        settings[name] = dict(options or {})
    if not measuring:                            # colours in code are most of the time
        settings.setdefault("pymdownx.highlight", {})["use_pygments"] = False
    drawn = measuring and drawings()
    if drawn:
        settings.setdefault("pymdownx.superfences", {})["custom_fences"] = [
            {"name": "mermaid", "class": "mermaid", "format": drawn}]
    md = markdown.Markdown(extensions=names, extension_configs=settings)
    return lambda text: md.reset().convert(text)


def find(name: str, chapters: list[str]) -> str:
    """A chapter named by its number (02.02) or its path."""
    for chapter in chapters:
        if name in (chapter, f"{chapter[:2]}.{chapter.split('/')[1][:2]}") or name.endswith(f"/{chapter}"):
            return chapter
    raise SystemExit(f"no chapter {name!r}; write its number, such as 02.02, or its path under full-guide")


def size_of(html: str, entry: dict, markdown: str) -> view.Size:
    headings, end = view.outline(html)
    folded = view.regions(headings, end, {fold["id"] for fold in entry["fold"]})
    return view.measure(html, [(heading.end, after) for heading, after in folded], view.commands(markdown))


def check(guide: Path = GUIDE, folder: Path | None = None) -> list[str]:
    entries, problems = load(folder)
    chapters = chapters_in(guide)
    problems += coverage(entries, chapters)
    render = renderer()
    for chapter in chapters:
        if chapter in entries:
            where, entry = entries[chapter]
            problems += entry_problems(where, chapter, entry, render((guide / chapter).read_text(encoding="utf-8")))
    return problems


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--headings", metavar="CHAPTER", help="list its headings with their ids, words and folds")
    parser.add_argument("--report", action="store_true", help="what the short view of each chapter saves")
    parser.add_argument("--ids", action="store_true", help="print every chapter's heading ids as JSON")
    args = parser.parse_args(argv)
    chapters = chapters_in(GUIDE)

    if args.headings or args.report or args.ids:
        entries, _ = load()
        render = renderer(measuring=not args.ids)
        if args.headings:
            chapter = find(args.headings, chapters)
            source = (GUIDE / chapter).read_text(encoding="utf-8")
            html = render(source)
            entry = entries.get(chapter, ("", {"fold": []}))[1]
            folds = {fold["id"] for fold in entry["fold"]}
            headings, end = view.outline(html)
            print(chapter)
            for heading, after in view.regions(headings, end, {heading.id for heading in headings[1:]}):
                words = view.measure(html[heading.end:after], []).words
                closed = "  [closed]" if heading.id in folds else ""
                print(f'{"#" * heading.level:<4} {heading.title}  id: {heading.id}  ({words} words){closed}')
            size = size_of(html, entry, source)
            print(f"the short view shows {size.share:.0%} of the words and saves about {size.saves:.0%} of the page"
                  + ("" if size.saves >= view.SAVES else f": under {view.SAVES:.0%}, so no switch"))
            return 0
        pages = {chapter: render((GUIDE / chapter).read_text(encoding="utf-8")) for chapter in chapters}
        if args.ids:
            print(json.dumps({chapter: [h.id for h in view.outline(html)[0]] for chapter, html in pages.items()}))
            return 0
        with_switch = 0
        for chapter, html in pages.items():
            size = size_of(html, entries.get(chapter, ("", {"fold": []}))[1],
                           (GUIDE / chapter).read_text(encoding="utf-8"))
            with_switch += size.saves >= view.SAVES
            print(f"{size.share:5.0%} of the words, saves {size.saves:4.0%}  "
                  f'{"switch" if size.saves >= view.SAVES else "  -   "}  {chapter}')
        print(f"{with_switch} of {len(pages)} chapters have the switch")
        return 0

    problems = check()
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print(f"{len(problems)} to fix", file=sys.stderr)
        return 1
    print(f"short view: the entries of all {len(chapters)} chapters match their headings")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
