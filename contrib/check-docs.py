#!/usr/bin/env python3
"""Checks the documentation against the source code. Run from anywhere:

    python3 -I contrib/check-docs.py          # list every document, then check them
    python3 -I contrib/check-docs.py --list   # only list them

It can only find what a program can find: a broken link, or a command, setting or source kind that the manual never
mentions. Whether a sentence is still true needs a person (or an assistant) to read it.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP = ("vendor", ".git", ".zig-cache", "zig-cache", "zig-out")


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf8") as f:
        return f.read()


def documents():
    found = []
    for directory, folders, names in os.walk(ROOT):
        folders[:] = sorted(f for f in folders if f not in SKIP)
        for name in sorted(names):
            if name.endswith(".md") or name.endswith(".example"):
                found.append(os.path.relpath(os.path.join(directory, name), ROOT))
    return found


def title_of(path):
    for line in read(path).split("\n"):
        line = line.strip().lstrip("#").strip()
        if line and not line.startswith(("---", "name:")):
            return line[:90]
    return ""


def broken_links(docs):
    for path in docs:
        if not path.endswith(".md") or path.endswith("template.md"):
            continue
        text = re.sub(r"```.*?```", "", read(path), flags=re.S)
        text = re.sub(r"`[^`\n]*`", "", text)
        for target in re.findall(r"\]\(([^)\s]+)\)", text):
            if re.match(r"[a-z]+:|#", target):
                continue
            file = os.path.normpath(os.path.join(ROOT, os.path.dirname(path), target.split("#")[0]))
            if not os.path.exists(file):
                yield "%s: broken link to %s" % (path, target)


def mentioned(word, text):
    return re.search(r"(?<![A-Za-z0-9_])" + re.escape(word) + r"(?![A-Za-z0-9_])", text) is not None


def missing_from_manual():
    manual = read("docs/manpages/dksearch.1.md")
    config = read("src/config.zig")
    for group, body in re.findall(r"const (\w+)_keys = \[_\]\[\]const u8\{(.*?)\};", config, flags=re.S):
        for key in re.findall(r'"([a-z0-9_]+)"', body):
            if not mentioned(key, manual):
                yield "manual: no mention of the %s setting `%s`" % (group, key)
    for command in re.findall(r'\.name = "([a-z-]+)"', read("src/help.zig")):
        if not mentioned(command, manual):
            yield "manual: no mention of the command `%s`" % command
    readme = read("README.md")
    for kind in re.findall(r'eql\(u8, kind, "([a-z]+)"\)\) return', read("src/optioninfo.zig")):
        for name, text in (("manual", manual), ("README", readme)):
            if not mentioned(kind, text):
                yield "%s: no mention of the source kind `%s`" % (name, kind)


def main():
    docs = documents()
    for path in docs:
        if not path.startswith("docs/decisions/0"):
            print("%-58s %s" % (path, title_of(path)))
    decisions = [d for d in docs if d.startswith("docs/decisions/0")]
    print("%-58s %d decision records (why things are the way they are)" % ("docs/decisions/", len(decisions)))
    if "--list" in sys.argv:
        return 0
    problems = list(broken_links(docs)) + list(missing_from_manual())
    print("\n%d problem(s) found" % len(problems))
    for problem in problems:
        print("  " + problem)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
