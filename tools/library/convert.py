#!/usr/bin/env python3
"""Convert a library's documents to Markdown with Docling, for dksearch to index (docs/decisions/0097).

    ~/.local/share/pipx/venvs/docling/bin/python convert.py --root /mnt/ebooks --out /some/folder needs.txt

The list names the files to convert, one path a line (inventory.py --list writes one). `ROOT/a/b.pdf` becomes
`OUT/a/b.pdf.md`, with `<!-- page break -->` between pages; the originals are only read. A file already converted and
unchanged since is skipped, so the run can be stopped and started again. A file that fails, or takes longer than
--timeout, is noted and left until --retry-failed. Give the source `converted_from = "ROOT"` in dksearch, so that a
passage cites the original and its page.
"""

import argparse
import json
import os
import select
import subprocess
import sys
import time

PAGE_BREAK = "<!-- page break -->"


def docling_engine():
    from docling.document_converter import DocumentConverter

    converter = DocumentConverter()

    def convert(path):
        document = converter.convert(path).document
        return document.export_to_markdown(page_break_placeholder=PAGE_BREAK, image_placeholder="")

    return convert


def fake_engine():
    """For the tests: the file's own words; "crash", "fail" and "hang" in them do that."""

    def convert(path):
        with open(path, encoding="utf-8") as f:
            text = f.read()
        if text.startswith("crash"):
            os._exit(3)
        if text.startswith("hang"):
            time.sleep(600)
        if text.startswith("fail"):
            raise ValueError("cannot read this one")
        return text

    return convert


def worker(engine, replies):
    """One path a line in, one JSON result a line out. A process of its own, so that a crash loses one file."""
    convert = {"docling": docling_engine, "fake": fake_engine}[engine]()
    with os.fdopen(replies, "w") as out:
        for line in sys.stdin:
            job = json.loads(line)
            try:
                text = convert(job["source"])
                if not text.strip():
                    raise ValueError("no text came out")
                part = job["target"] + ".part"
                with open(part, "w", encoding="utf-8") as f:
                    f.write(text)
                os.replace(part, job["target"])
                result = {"ok": True}
            except Exception as e:  # any failure of one file is noted, and the run goes on
                result = {"ok": False, "why": f"{type(e).__name__}: {e}"[:300]}
            out.write(json.dumps(result) + "\n")
            out.flush()


class Worker:
    def __init__(self, engine):
        # Replies come over a pipe of their own: the libraries print what they like on stdout.
        read, write = os.pipe()
        self.process = subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), "--worker", engine, str(write)],
            stdin=subprocess.PIPE, pass_fds=(write,), text=True,
        )
        os.close(write)
        self.replies = read
        self.buffer = b""

    def convert(self, source, target, timeout):
        """(ok, why). Not ok and the worker gone: it must be replaced."""
        try:
            self.process.stdin.write(json.dumps({"source": source, "target": target}) + "\n")
            self.process.stdin.flush()
        except OSError:
            return False, "the converter stopped"
        end = time.monotonic() + timeout
        while b"\n" not in self.buffer:
            left = end - time.monotonic()
            if left <= 0 or not select.select([self.replies], [], [], left)[0]:
                self.close(kill=True)
                return False, f"took longer than {timeout} s"
            got = os.read(self.replies, 65536)
            if not got:
                self.close(kill=True)
                return False, "the converter crashed"
            self.buffer += got
        line, self.buffer = self.buffer.split(b"\n", 1)
        reply = json.loads(line)
        return reply["ok"], reply.get("why", "")

    def close(self, kill=False):
        if self.process is None:
            return
        if kill:
            self.process.kill()
        try:
            self.process.stdin.close()
        except OSError:
            pass
        self.process.wait()
        os.close(self.replies)
        self.process = None


def load_state(path):
    state = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    entry = json.loads(line)
                    state[entry["file"]] = entry
                except (ValueError, KeyError):
                    pass  # a line cut off by a stop
    except FileNotFoundError:
        pass
    return state


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("list", help="a file naming what to convert, one path a line")
    p.add_argument("--root", required=True, help="the library the paths are in")
    p.add_argument("--out", required=True, help="where the Markdown goes (not inside the library)")
    p.add_argument("--limit", type=int, default=0, help="stop after converting this many (a sample run)")
    p.add_argument("--timeout", type=int, default=3600, help="seconds for one file (default 3600)")
    p.add_argument("--retry-failed", action="store_true")
    p.add_argument("--engine", default="docling", choices=["docling", "fake"], help=argparse.SUPPRESS)
    a = p.parse_args(argv)

    root, out = os.path.realpath(a.root), os.path.realpath(a.out)
    if os.path.commonpath([root, out]) == root:
        p.error("--out must not be inside --root")
    os.makedirs(out, exist_ok=True)
    state_path = os.path.join(out, ".state.jsonl")
    state = load_state(state_path)
    with open(a.list, encoding="utf-8", errors="surrogateescape") as f:
        sources = [line.rstrip("\n") for line in f if line.strip()]

    done = skipped = failed = 0
    current = None
    with open(state_path, "a", encoding="utf-8") as log:
        for number, listed in enumerate(sources, 1):
            if a.limit and done + failed >= a.limit:
                break
            source = os.path.realpath(listed)
            rel = os.path.relpath(source, root)
            if rel.startswith(".." + os.sep):
                print(f"outside the library, left alone: {listed}", file=sys.stderr)
                continue
            try:
                st = os.stat(source)
            except OSError as e:
                print(f"{rel}: {e.strerror}", file=sys.stderr)
                failed += 1
                continue
            target = os.path.join(out, rel + ".md")
            before = state.get(rel)
            if before and before["size"] == st.st_size and before["mtime"] == int(st.st_mtime):
                if (before["ok"] and os.path.exists(target)) or (not before["ok"] and not a.retry_failed):
                    skipped += 1
                    continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            if current is None or current.process is None:
                current = Worker(a.engine)
            started = time.monotonic()
            ok, why = current.convert(source, target, a.timeout)
            seconds = round(time.monotonic() - started, 1)
            done += ok
            failed += not ok
            entry = {"file": rel, "size": st.st_size, "mtime": int(st.st_mtime), "ok": ok, "seconds": seconds}
            if not ok:
                entry["why"] = why
            else:
                entry["output_bytes"] = os.path.getsize(target)
            state[rel] = entry
            log.write(json.dumps(entry) + "\n")
            log.flush()
            print(f"[{number}/{len(sources)}] {'ok    ' if ok else 'FAILED'} {seconds:8.1f} s  {rel}" + ("" if ok else f"  ({why})"), flush=True)
    if current is not None:
        current.close()
    with open(os.path.join(out, ".failures.txt"), "w", encoding="utf-8", errors="surrogateescape") as f:
        f.writelines(f"{e['file']}\t{e.get('why', '')}\n" for e in state.values() if not e["ok"])
    print(f"converted {done}, unchanged or left {skipped}, failed {failed}")
    return 1 if failed else 0


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--worker":
        worker(sys.argv[2], int(sys.argv[3]))
    else:
        sys.exit(main())
