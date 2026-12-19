#!/usr/bin/env python3
"""Collect the red tests of one or more `swift test` logs into a Markdown report.

The nightly flake census (`ci-extended.yml`) runs the suite several times and posts this report to
the flake-tracking issue. A flake that only blocks an unrelated merge is looked up there and fixed
in a planned batch, not in the middle of that merge (2026-12-19).

Swift Testing reports a red test as `✘ Test "<name>" ... failed after`, and an expectation as
`✘ Test "<name>" recorded an issue ... at <file>:<line>:<col>: <text>`. XCTest reports
`error: -[<Module>.<Class> <method>] : <text>`.

A pass that crashed or was killed as a hang prints no such line. When `<log>.exit` exists and holds a
non-zero status but the log names no red test, the report lists that pass on its own, so a crash
never reads as a green run.

Usage: flake-census.py <title> <log>...   (prints Markdown; exit 0 even when tests were red)
"""
import collections
import pathlib
import re
import sys

FAILED = re.compile(r'✘ Test "(?P<name>[^"]+)"(?: with \d+ test cases)? failed after')
ISSUE = re.compile(r'✘ Test "(?P<name>[^"]+)" recorded an issue.*? at (?P<where>[\w+./-]+\.swift:\d+)')
XCTEST = re.compile(r"error: -\[(?P<name>[\w.]+ \w+)\]")
TIMESTAMP = re.compile(r"^\S+\t[^\t]*\t\d{4}-\d\d-\d\dT[\d:.]+Z ")


def red_tests(text: str):
    """Each red test once per log, with the first place it recorded an issue."""
    where = {}
    for line in text.splitlines():
        line = TIMESTAMP.sub("", line)
        if m := ISSUE.search(line):
            where.setdefault(m["name"], m["where"])
        elif m := FAILED.search(line):
            where.setdefault(m["name"], "")
        elif m := XCTEST.search(line):
            where.setdefault(m["name"], "")
    return where


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    title, logs = argv[1], argv[2:]
    seen = collections.Counter()
    places = {}
    unexplained = []
    for log in logs:
        red = red_tests(pathlib.Path(log).read_text(errors="replace"))
        for name, place in red.items():
            seen[name] += 1
            places.setdefault(name, place)
        status_file = pathlib.Path(log + ".exit")
        status = status_file.read_text().strip() if status_file.exists() else "0"
        if status != "0" and not red:
            reason = "killed as a hang (watchdog)" if status == "124" else f"exit {status}, likely a crash"
            unexplained.append(f"- `{pathlib.Path(log).name}`: {reason}, no red test named. Read the log.")
    lines = [f"### {title}", ""]
    if unexplained:
        lines += ["Passes that ended without naming a red test:", *unexplained, ""]
    if not seen and not unexplained:
        lines.append(f"All {len(logs)} runs green.")
    elif seen:
        lines += [f"{len(seen)} red test(s) across {len(logs)} run(s).", "",
                  "| Test | Red in | First issue at |", "|---|---|---|"]
        for name, count in seen.most_common():
            cell = name.replace("|", "\\|")
            lines.append(f"| {cell} | {count} of {len(logs)} | {places[name] or 'n/a'} |")
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
