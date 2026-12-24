"""Write the numbers of the start page (full-guide/README.md) from the chapters.

    python3 tools/reader/start_page.py            write them
    python3 tools/reader/start_page.py --check    fail if one is out of date

A number stands between <!-- size:NAME --> and <!-- /size -->. The chapters of a
goal are the ones its path lists in Appendix E or G; the hours add up the
"Estimated time" of each (hours.py says what that leaves out).
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import hours

GUIDE = Path(__file__).resolve().parents[2] / "full-guide"
PAGE = "README.md"
SLOT = re.compile(r"(<!-- size:([a-z-]+) -->)(.*?)(<!-- /size -->)", re.S)
CHAPTER_LINK = re.compile(r"\((?:\.\./)?(\d\d)-[^/)]+/(\d\d)-[^)#]+\.md(?:#[^)]*)?\)")


def section(text: str, heading: str) -> str:
    """The text under a heading, up to the next one of its level or higher."""
    level = len(heading) - len(heading.lstrip("#"))
    found = re.search(rf"^{re.escape(heading)}\b.*?$(.*?)(?=^#{{1,{level}}} |\Z)", text, re.S | re.M)
    if not found:
        raise SystemExit(f"no section `{heading}`")
    return found[1]


def from_table(text: str) -> list[str]:
    """Appendix E: the chapters its path links in the table."""
    rows = "\n".join(line for line in text.splitlines() if line.startswith("|"))
    return list(dict.fromkeys(f"{part}.{chapter}" for part, chapter in CHAPTER_LINK.findall(rows)))


def from_stage(text: str) -> list[str]:
    """Appendix G: the chapters a stage lists, `- [12.01 Title][c12.01]. ...`."""
    listed = re.findall(r"^- \[(\d\d\.\d\d) ", text, re.M)
    said = re.search(r"^(\d+) chapters?,", text, re.M)
    if not said or int(said[1]) != len(listed):
        raise SystemExit(f"Appendix G counts {said and said[1]} chapters in a stage that lists {len(listed)}")
    return listed


def about(minutes: int) -> str:
    return f"about {round(minutes / 60)} hours"


def sizes(guide: Path = GUIDE) -> dict[str, str]:
    paths = (guide / "appendix/E-learning-paths.md").read_text(encoding="utf-8")
    mastery = (guide / "appendix/G-mastery-path.md").read_text(encoding="utf-8")
    chapters = {code: hours.minutes(path.read_text(encoding="utf-8")) for code, path in hours.chapters(guide).items()}

    def size(listed: list[str]) -> str:
        unknown = [code for code in listed if code not in chapters]
        if unknown or not listed:
            raise SystemExit(f"a path lists chapters that do not exist: {unknown or 'none at all'}")
        return f"{len(listed)} chapters, {about(sum(chapters[code] or 0 for code in listed))}"

    boxes = [int(box) for box in re.findall(
        r"^\| \d+ \| [^|]+ \| [a-z]+ \| (\d+) \| S\d+ \|$", section(mastery, "### The scenario table"), re.M)]
    silent = [code for code, minutes in chapters.items() if minutes is None]
    return {
        "first-app": size(from_table(section(paths, "## Path 1"))),
        "production": size(from_table(section(paths, "## Path 2"))),
        "platform": size(from_table(section(paths, "## Path 3"))),
        "models": size(from_stage(section(mastery, "### S9"))),
        "repair": size(from_stage(section(mastery, "### S4")) + from_stage(section(mastery, "### S5"))),
        "scenarios": f"{len(boxes)} broken clusters, {about(sum(boxes))}",
        "guide": f"{len(chapters)} chapters",
        "not-counted": f"{len(silent)} chapters give no such time and count as zero ({', '.join(silent)})",
    }


def fill(page: str, values: dict[str, str]) -> str:
    def put(slot: re.Match) -> str:
        if slot[2] not in values:
            raise SystemExit(f"{PAGE}: unknown size `{slot[2]}`; known: {', '.join(values)}")
        return slot[1] + values[slot[2]] + slot[4]
    return SLOT.sub(put, page)


def main() -> int:
    target = GUIDE / PAGE
    page = target.read_text(encoding="utf-8")
    fresh = fill(page, sizes())
    if fresh == page:
        return 0
    if "--check" in sys.argv[1:]:
        for old, new in zip(SLOT.finditer(page), SLOT.finditer(fresh)):
            if old[3] != new[3]:
                print(f"{target}: `{old[3]}` should be `{new[3]}`. Run `make start-page`.", file=sys.stderr)
        return 1
    target.write_text(fresh, encoding="utf-8")
    print(f"{target}: numbers updated")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
