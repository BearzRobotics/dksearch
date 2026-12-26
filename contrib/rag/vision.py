#!/usr/bin/env python3
"""Optional: reads the books that convert.py held back, one page picture at a time, with a vision model in Ollama.

    vision.py SOURCE OUT [--model NAME] [--ollama URL] [--wait]

convert.py sets a book aside (OUT/held.lst) when Tesseract would read it badly, which mostly means old type. A vision
model does better, but it is slow and needs a graphics card. It can also write a believable wrong word, so check any
quotation against the page picture in dksearch's sources panel.

Every page is saved as it is read, so a stopped run goes on where it was. --wait holds off until both convert.py runs
have finished, so that they do not compete for the graphics card.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

# Set from the command line in main().
ROOT = ""
MODEL = "gemma4:12b"
OLLAMA = "http://127.0.0.1:11434"
BLANK = "[no readable text]"
PROMPT = ("Transcribe the printed text of this page from an old book exactly as printed, keeping its spelling, one column "
          "after the other. Write the long s as s. Output only the transcription. Do not add, complete or guess text: put "
          "[illegible] where you cannot read a word. If the page has no readable text (blank, a cover, or only marks and "
          "show-through), reply with exactly " + BLANK)


def ink(pdf, page, work):
    """How much Tesseract can make out on a page: the count of words it is fairly sure of."""
    subprocess.run(["pdftoppm", "-f", str(page), "-l", str(page), "-r", "150", "-gray", "-png", "-singlefile", pdf,
                    work + "/small"], check=True, capture_output=True, timeout=300)
    out = subprocess.run(["tesseract", work + "/small.png", "-", "-l", "eng", "tsv"], capture_output=True, timeout=300,
                         env={**os.environ, "OMP_THREAD_LIMIT": "4"}).stdout.decode("utf8", "replace")
    words = 0
    for line in out.splitlines()[1:]:
        f = line.split("\t")
        words += len(f) == 12 and float(f[10]) > 60 and len(re.findall("[A-Za-z]", f[11])) >= 3
    return words


def check_model():
    """Raise unless the model still answers a question without a picture."""
    body = json.dumps({"model": MODEL, "stream": False, "think": False, "options": {"num_predict": 1, "num_ctx": 8192},
                       "messages": [{"role": "user", "content": "Say yes."}]}).encode()
    urllib.request.urlopen(OLLAMA + "/api/chat", body, timeout=900).read()


def read_page(pdf, page, work):
    if ink(pdf, page, work) < 3:
        return ""  # a model asked to read an empty page makes one up
    subprocess.run(["pdftoppm", "-f", str(page), "-l", str(page), "-r", "250", "-gray", "-png", "-singlefile", pdf,
                    work + "/page"], check=True, capture_output=True, timeout=300)
    with open(work + "/page.png", "rb") as f:
        image = base64.b64encode(f.read()).decode()
    for temperature in (0, 0.2, 0.5):
        body = json.dumps({"model": MODEL, "stream": False, "think": False,
                           "options": {"temperature": temperature, "num_ctx": 8192, "num_predict": 4096},
                           "messages": [{"role": "user", "content": PROMPT, "images": [image]}]}).encode()
        try:
            reply = json.load(urllib.request.urlopen(OLLAMA + "/api/chat", body, timeout=900))
        except urllib.error.HTTPError as error:
            print("page %d of %s: %s %s" % (page, pdf, error, error.read()[:200]), file=sys.stderr)
            check_model()  # a wrong model name or a broken server ends the run: it is not this page
            time.sleep(20)
            continue
        if reply.get("done_reason") == "length":
            continue  # the model ran on, repeating itself
        text = reply["message"]["content"].strip()
        return "" if BLANK in text else text
    # Ollama answers, so it is this page. (If it does not answer at all the error ends the run, to be tried again.)
    return "[this page could not be read]"


def page_count(pdf):
    info = subprocess.run(["pdfinfo", pdf], capture_output=True, timeout=60).stdout.decode("utf8", "replace")
    return next((int(l.split()[1]) for l in info.splitlines() if l.startswith("Pages:")), 0)


def book(pdf, outdir, work, last=None):
    rel = os.path.splitext(os.path.relpath(pdf, ROOT))[0]
    target = os.path.join(outdir, rel + ".md")
    if os.path.exists(target):
        return None
    kept = os.path.join(outdir, "..", "vision-pages", hashlib.sha1(os.fsencode(rel)).hexdigest())
    os.makedirs(kept, exist_ok=True)
    pages = []
    for n in range(1, min(page_count(pdf), last or 10**9) + 1):
        done = os.path.join(kept, "%d.txt" % n)
        if not os.path.exists(done):
            text = read_page(pdf, n, work)
            with open(done + ".part", "w", encoding="utf-8") as out:
                out.write(text)
            os.replace(done + ".part", done)
        with open(done, encoding="utf-8") as f:
            pages.append(f.read())
    os.makedirs(os.path.dirname(target), exist_ok=True)
    note = "<!-- read from page pictures by %s; check quotations against the page -->\n\n" % MODEL
    with open(target + ".part", "w", encoding="utf-8") as out:
        out.write(note + "\n\n<!-- page break -->\n\n".join(pages))
    os.replace(target + ".part", target)
    return len(pages)


def main():
    global ROOT, MODEL, OLLAMA
    parser = argparse.ArgumentParser(description="Read held-back books with a vision model.")
    parser.add_argument("source", help="the folder of PDFs given to convert.py")
    parser.add_argument("out", help="the Markdown folder given to convert.py")
    parser.add_argument("--model", default=MODEL, help="an Ollama model that can read pictures")
    parser.add_argument("--ollama", default=OLLAMA, help="where Ollama listens")
    parser.add_argument("--wait", action="store_true", help="wait for both convert.py runs to finish")
    args = parser.parse_args()
    ROOT, outdir = os.path.abspath(args.source), os.path.abspath(args.out)
    MODEL, OLLAMA = args.model, args.ollama.rstrip("/")
    with tempfile.TemporaryDirectory() as work:
        while args.wait and not all(os.path.exists(os.path.join(outdir, m)) for m in ("done", "done-scanned")):
            time.sleep(600)
        if not os.path.exists(os.path.join(outdir, "held.lst")):
            print("nothing was held back")
            return
        with open(os.path.join(outdir, "held.lst"), "rb") as f:
            held = list(dict.fromkeys(os.fsdecode(p) for p in f.read().split(b"\0") if p))
        with open(os.path.join(outdir, "convert-vision.log"), "a", errors="surrogateescape") as log:
            for rel in held:
                start = time.monotonic()
                try:
                    pages = book(os.path.join(ROOT, rel), outdir, work)
                    if pages is None:
                        continue
                    status = "ok"
                except urllib.error.URLError:
                    raise
                except Exception as error:
                    pages, status = 0, "failed: " + " ".join(str(error).split())[:200]
                log.write("%s\tpages=%d\tseconds=%.1f\t%s\n" % (status, pages, time.monotonic() - start, rel))
                log.flush()


if __name__ == "__main__":
    main()
