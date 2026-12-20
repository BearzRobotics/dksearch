#!/usr/bin/env python3
"""What is in a library, and which of its PDFs need Docling (docs/decisions/0097). Reads only.

    python3 inventory.py /mnt/ebooks --exclude LFS --exclude caselaw --sample 1000 --list needs.txt

Every file is counted by type. A random sample of the PDFs is read with pdfinfo and pdftotext: five pages from the
middle, since covers say little. A PDF with next to no text there is a scan and needs OCR. With --all every PDF is
read, and --list then names those that need it. Whether a page has tables or columns cannot be told this way.
"""

import argparse
import collections
import concurrent.futures
import os
import random
import subprocess
import sys

# Characters a page: under `SCAN` there is no usable text layer, under `THIN` a poor or partial one.
SCAN, THIN = 50, 500
# What dksearch reads as it is.
READ_AS_IS = {".txt", ".md", ".html", ".htm", ".docx", ".odt", ".epub"}


def run(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, timeout=120)
    except (subprocess.TimeoutExpired, OSError):
        return None


def look(path):
    """(kind, pages): kind is text, thin, scan or unreadable."""
    info = run(["pdfinfo", "--", path])
    if info is None or info.returncode != 0:
        return "unreadable", 0
    pages = 0
    for line in info.stdout.decode("utf-8", "replace").splitlines():
        if line.startswith("Pages:"):
            pages = int(line.split()[1])
    if pages <= 0:
        return "unreadable", 0
    first = max(1, pages // 2 - 2)
    last = min(pages, first + 4)
    out = run(["pdftotext", "-f", str(first), "-l", str(last), "--", path, "-"])
    if out is None or out.returncode != 0:
        return "unreadable", pages
    per_page = len(b"".join(out.stdout.split())) / (last - first + 1)
    return ("scan" if per_page < SCAN else "thin" if per_page < THIN else "text"), pages


def walk(root, excluded):
    for folder, dirs, files in os.walk(root):
        rel = os.path.relpath(folder, root)
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and os.path.normpath(os.path.join(rel, d)) not in excluded)
        for name in sorted(files):
            path = os.path.join(folder, name)
            if not name.startswith(".") and os.path.isfile(path) and not os.path.islink(path):
                yield path


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("root")
    p.add_argument("--exclude", action="append", default=[], help="a folder below the root to leave out")
    p.add_argument("--sample", type=int, default=1000, help="PDFs to read (default 1000)")
    p.add_argument("--all", action="store_true", help="read every PDF")
    p.add_argument("--list", help="write the paths of PDFs that are scans or thin to this file")
    p.add_argument("--workers", type=int, default=4)
    p.add_argument("--seed", type=int, default=1)
    a = p.parse_args()

    count, size, pdfs = collections.Counter(), collections.Counter(), []
    for path in walk(a.root, {os.path.normpath(e) for e in a.exclude}):
        ext = os.path.splitext(path)[1].lower()
        group = "pdf" if ext == ".pdf" else "read as it is" if ext in READ_AS_IS else "other"
        count[group] += 1
        size[group] += os.path.getsize(path)
        if ext == ".pdf":
            pdfs.append(path)
    for group in ("pdf", "read as it is", "other"):
        print(f"{group:14} {count[group]:8} files {size[group] / 1e9:8.1f} GB")

    chosen = pdfs if a.all or len(pdfs) <= a.sample else random.Random(a.seed).sample(pdfs, a.sample)
    kinds, pages, need = collections.Counter(), collections.Counter(), []
    with concurrent.futures.ThreadPoolExecutor(a.workers) as pool:
        for path, (kind, n) in zip(chosen, pool.map(look, chosen)):
            kinds[kind] += 1
            pages[kind] += n
            if kind in ("scan", "thin"):
                need.append(path)
    if not chosen:
        return
    scale = len(pdfs) / len(chosen)
    print(f"\nPDFs read: {len(chosen)} of {len(pdfs)}" + ("" if scale == 1 else " (figures below are estimates for all)"))
    for kind in ("text", "thin", "scan", "unreadable"):
        print(f"{kind:11} {100 * kinds[kind] / len(chosen):5.1f}%  about {round(kinds[kind] * scale):7} files {round(pages[kind] * scale):9} pages")
    if a.list:
        with open(a.list, "w", encoding="utf-8", errors="surrogateescape") as f:
            f.writelines(x + "\n" for x in need)


if __name__ == "__main__":
    sys.exit(main())
