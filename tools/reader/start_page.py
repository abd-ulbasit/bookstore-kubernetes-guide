"""Write the sizes of the goals, paths and stages from the chapters.

    python3 tools/reader/start_page.py            write them
    python3 tools/reader/start_page.py --check    fail if one is out of date

A size stands between <!-- size:NAME --> and <!-- /size --> on one of PAGES. The
chapters of a goal are the ones that its path lists in Appendix E or G.

Hours are a range, because the guide counts them in two ways that differ by a
factor of three to six. The low end adds up the "Estimated time" of each chapter
(hours.py says what that leaves out). The high end is the pace of Appendix G,
which is PACE lines of a chapter an hour and one hour for each lab.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import hours

GUIDE = Path(__file__).resolve().parents[2] / "full-guide"
PAGES = ("README.md", "how-to-use.md", "appendix/E-learning-paths.md", "appendix/G-mastery-path.md")
EVIDENCE = "examples/security-lab/evidence"      # one transcript, 02-07.txt, for each lab
PACE = 350
SLOT = re.compile(r"(<!-- size:([a-z0-9-]+) -->)(.*?)(<!-- /size -->)", re.S)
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


def rough(exact: float) -> int:
    """Hours to plan with: whole ones, and from 10 on in steps of 5."""
    return round(exact) if exact < 10 else 5 * round(exact / 5)


def sizes(guide: Path = GUIDE) -> dict[str, str]:
    paths = (guide / "appendix/E-learning-paths.md").read_text(encoding="utf-8")
    mastery = (guide / "appendix/G-mastery-path.md").read_text(encoding="utf-8")
    estimated, planned, silent = {}, {}, []
    for code, path in hours.chapters(guide).items():
        text = path.read_text(encoding="utf-8")
        minutes = hours.minutes(text)
        if minutes is None:
            silent.append(code)
        estimated[code] = (minutes or 0) / 60
        lab = (guide / EVIDENCE / f"{code.replace('.', '-')}.txt").is_file()
        planned[code] = text.count("\n") / PACE + lab

    def total(listed: list[str]) -> tuple[float, float]:
        unknown = [code for code in listed if code not in estimated]
        if unknown or not listed:
            raise SystemExit(f"a path lists chapters that do not exist: {unknown or 'none at all'}")
        return sum(estimated[code] for code in listed), sum(planned[code] for code in listed)

    def span(listed: list[str]) -> str:
        low, high = total(listed)
        return f"{rough(low)} to {rough(high)}"

    def size(listed: list[str]) -> str:
        return f"{len(listed)} chapters, about {span(listed)} hours"

    stages = [from_stage(section(mastery, f"### S{number}")) for number in range(10)]
    main_route = [code for stage in stages for code in stage]
    stages.append([code for code in estimated if code not in main_route])          # S10, the electives
    boxes = [(int(box), int(stage)) for box, stage in re.findall(
        r"^\| \d+ \| [^|]+ \| [a-z]+ \| (\d+) \| S(\d+) \|$", section(mastery, "### The scenario table"), re.M)]
    fair = [box for box, stage in boxes if stage <= 5]
    path = {number: from_table(section(paths, f"## Path {number}")) for number in (1, 2, 3)}
    return {
        "first-app": size(path[1]),
        "production": size(path[2]),
        "platform": size(path[3]),
        "models": size(stages[9]),
        "before-repair": f"{sum(map(len, stages[:4]))} chapters",
        "before-models": f"{sum(map(len, stages[:9]))} chapters",
        "repair": size(stages[4] + stages[5]),
        "scenarios": f"{len(fair)} of the {len(boxes)} broken clusters, about {rough(sum(fair) / 60)} hours",
        "guide": f"{len(estimated)} chapters",
        "not-counted": f"{len(silent)} chapters ({', '.join(silent)})",
        **{f"part-{part}": span([code for code in path[2] if code.startswith(part)])
           for part in sorted({code[:2] for code in path[2]})},
        **{f"s{number}": f"{total(stage)[0]:.1f}" for number, stage in enumerate(stages)},
    }


def fill(page: str, values: dict[str, str]) -> str:
    def put(slot: re.Match) -> str:
        if slot[2] not in values:
            raise SystemExit(f"unknown size `{slot[2]}`; known: {', '.join(values)}")
        return slot[1] + values[slot[2]] + slot[4]
    return SLOT.sub(put, page)


def main() -> int:
    values, stale = sizes(), 0
    for name in PAGES:
        page = (GUIDE / name).read_text(encoding="utf-8")
        fresh = fill(page, values)
        if fresh == page:
            continue
        if "--check" not in sys.argv[1:]:
            (GUIDE / name).write_text(fresh, encoding="utf-8")
            print(f"{name}: numbers updated")
            continue
        stale = 1
        for old, new in zip(SLOT.finditer(page), SLOT.finditer(fresh)):
            if old[3] != new[3]:
                print(f"{name}: `{old[3]}` should be `{new[3]}`. Run `make start-page`.", file=sys.stderr)
    return stale


if __name__ == "__main__":
    raise SystemExit(main())
