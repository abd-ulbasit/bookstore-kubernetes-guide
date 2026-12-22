#!/usr/bin/env python3
"""Print a Markdown table of a complete Trivy JSON report, by severity.

security-scan.yml appends it to the job summary. The Security tab shows a
filtered set; this table counts everything in the report, including the
findings that no released version fixes.

Usage: trivy-counts.py TITLE REPORT.json
"""

import collections
import json
import sys

SEVERITIES = ("CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN")


def main(title: str, report_path: str) -> None:
    with open(report_path, encoding="utf-8") as handle:
        results = json.load(handle).get("Results") or []
    vulns, unfixed = collections.Counter(), collections.Counter()
    misconfigs, secrets = collections.Counter(), collections.Counter()
    for result in results:
        for item in result.get("Vulnerabilities") or []:
            vulns[item.get("Severity", "UNKNOWN")] += 1
            if not item.get("FixedVersion"):
                unfixed[item.get("Severity", "UNKNOWN")] += 1
        for item in result.get("Misconfigurations") or []:
            if item.get("Status") == "FAIL":
                misconfigs[item.get("Severity", "UNKNOWN")] += 1
        for item in result.get("Secrets") or []:
            secrets[item.get("Severity", "UNKNOWN")] += 1

    print(f"### Complete Trivy result: {title}")
    print()
    print("| Severity | Vulnerabilities | of which unfixed "
          "| Misconfigurations | Secrets |")
    print("|---|---:|---:|---:|---:|")
    columns = (vulns, unfixed, misconfigs, secrets)
    for severity in SEVERITIES:
        cells = " | ".join(str(column[severity]) for column in columns)
        print(f"| {severity} | {cells} |")
    totals = " | ".join(str(sum(column.values())) for column in columns)
    print(f"| Total | {totals} |")
    print()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
