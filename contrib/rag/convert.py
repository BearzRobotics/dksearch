#!/usr/bin/env python3
"""Turns a folder of PDFs into Markdown that dksearch can index, using Docling.

    convert.py SOURCE OUT [--skip-scanned | --only-scanned] [options]

SOURCE is the folder of PDFs (subfolders included). OUT receives one .md file for each PDF, in the same subfolders and
with the same name. Pages are separated by "<!-- page break -->", which is how dksearch knows page numbers.

It can be stopped at any time and started again: a book that already has its .md file is skipped.

    --skip-scanned    convert only PDFs that already contain text; list the rest in OUT/scanned.lst
    --only-scanned    convert only scanned PDFs, reading the pages with Tesseract first
    --pages N         stop each book after page N (for trying things out)
    --lang CODE       Tesseract language (default: eng)
    --min-free GB     stop when the disk holding OUT has less than this free (default: 10)

One line for each book is added to OUT/convert.log (convert-scanned.log with --only-scanned):
ok, scanned, held-old, held-rough, crashed, partial_success or failed. See docs/guides/rag-almalinux9.md.
"""
import argparse
import gc
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

# The default reader shuffles the words of justified columns (seen in case law).
from docling.backend.pypdfium2_backend import PyPdfiumDocumentBackend
from docling.datamodel.accelerator_options import AcceleratorDevice, AcceleratorOptions
from docling.datamodel.base_models import InputFormat
from docling.datamodel.pipeline_options import PdfPipelineOptions
from docling.document_converter import DocumentConverter, PdfFormatOption
from docling_core.types.doc import ImageRefMode

# Set from the command line in main().
ROOT = ""
MIN_FREE_BYTES = 10 * 10**9
LANGUAGE = "eng"
CORES = os.cpu_count() or 4
PAGES_AT_ONCE = 50
WORD_LIST = "/usr/share/dict/words"
# Ghostscript (under ocrmypdf) may not write its scratch files outside the system's temporary folders.
OCR_TMP = "/var/tmp/dksearch-ocr"
# Tesseract reads old type badly (the long s, worn letters). Such books are held for a better reader, not saved rough.
OLDEST_YEAR = 1850
LEAST_REAL_WORDS = 0.80
# An old book that brings its own text layer must read better than that to be trusted.
LEAST_REAL_WORDS_OLD = 0.92


def has_text(path):
    """True when the first pages carry a text layer."""
    try:
        out = subprocess.run(["pdftotext", "-q", "-l", "20", path, "-"], capture_output=True, timeout=120).stdout
        info = subprocess.run(["pdfinfo", path], capture_output=True, timeout=60).stdout.decode("utf8", "replace")
        pages = int(next(line for line in info.splitlines() if line.startswith("Pages:")).split()[1])
    except (subprocess.SubprocessError, StopIteration, ValueError):
        return False
    return len(out.strip()) / max(1, min(pages, 20)) >= 200


def year_in_name(path):
    """The earliest year in brackets or after a space in the book's name, such as "(1705 Vol I)"; None if none."""
    years = [int(y) for y in re.findall(r"(?<![0-9])(1[5-9][0-9][0-9])(?![0-9])", os.path.basename(path))]
    return min(years) if years else None


def real_words(path):
    """The share of the longer words of the first 60 pages that are in the system's word list."""
    text = subprocess.run(["pdftotext", "-q", "-l", "60", path, "-"], capture_output=True, timeout=300).stdout
    found = re.findall(r"[A-Za-z]{4,}", text.decode("utf8", "replace"))
    if len(found) < 100:
        return 1.0
    if not os.path.exists(WORD_LIST):
        return 1.0  # no word list, so the quality check cannot be made
    with open(WORD_LIST, encoding="utf8", errors="replace") as f:
        known = {line.strip().lower() for line in f}
    good = 0
    for word in (w.lower() for w in found):
        good += word in known or word.rstrip("s") in known or word[:-2] in known or word[:-1] in known
    return good / len(found)


def rough_text(path, year):
    """True if a book's own text layer is too poor to convert."""
    try:
        share = real_words(path)
    except subprocess.SubprocessError:
        return False
    old = year is not None and year < OLDEST_YEAR
    return share < (LEAST_REAL_WORDS_OLD if old else LEAST_REAL_WORDS)


def finest_image(path):
    """The highest resolution of any picture in the PDF, in dots per inch."""
    out = subprocess.run(["pdfimages", "-list", path], capture_output=True, timeout=600).stdout.decode("utf8", "replace")
    rows = (line.split() for line in out.splitlines()[2:])
    return max((int(r[-4]) for r in rows if len(r) > 13 and r[-4].isdigit()), default=0)


def jpeg_size(data):
    """Width, height and number of colour parts of a JPEG, from its frame header."""
    at = 2
    while at + 9 < len(data):
        marker, length = data[at + 1], int.from_bytes(data[at + 2:at + 4], "big")
        if marker in (0xC0, 0xC1, 0xC2):
            return (int.from_bytes(data[at + 7:at + 9], "big"), int.from_bytes(data[at + 5:at + 7], "big"),
                    data[at + 9])
        at += 2 + length
    raise ValueError("not a JPEG")


def pdf_of_jpegs(images, target, dpi):
    """One page per JPEG, the pictures copied as they are and held in memory one at a time."""
    offsets = {}
    with open(target, "wb") as out:
        def obj(number, body, stream=None):
            offsets[number] = out.tell()
            out.write(b"%d 0 obj\n%s\n" % (number, body))
            if stream is not None:
                out.write(b"stream\n")
                out.write(stream)
                out.write(b"\nendstream\n")
            out.write(b"endobj\n")

        out.write(b"%PDF-1.5\n")
        kids = b" ".join(b"%d 0 R" % (3 + 3 * i) for i in range(len(images)))
        obj(1, b"<< /Type /Catalog /Pages 2 0 R >>")
        obj(2, b"<< /Type /Pages /Count %d /Kids [%s] >>" % (len(images), kids))
        for i, name in enumerate(images):
            with open(name, "rb") as f:
                data = f.read()
            width, height, parts = jpeg_size(data)
            w, h = width * 72 / dpi, height * 72 / dpi
            page = 3 + 3 * i
            draw = b"q %.2f 0 0 %.2f 0 0 cm /I Do Q" % (w, h)
            obj(page, b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.2f %.2f] /Contents %d 0 R "
                      b"/Resources << /XObject << /I %d 0 R >> >> >>" % (w, h, page + 1, page + 2))
            obj(page + 1, b"<< /Length %d >>" % len(draw), draw)
            obj(page + 2, b"<< /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /Device%s "
                          b"/BitsPerComponent 8 /Filter /DCTDecode /Length %d >>"
                          % (width, height, b"Gray" if parts == 1 else b"RGB", len(data)), data)
        table = out.tell()
        count = len(offsets) + 1
        out.write(b"xref\n0 %d\n0000000000 65535 f \n" % count)
        for number in range(1, count):
            out.write(b"%010d 00000 n \n" % offsets[number])
        out.write(b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (count, table))


def flattened(path, work, pages):
    """A copy of `path` as plain 300 dpi page pictures. ocrmypdf draws a whole page as finely as its finest picture,
    so one small 2,900 dpi ornament would otherwise make every page too large for memory."""
    subprocess.run(["pdftoppm", "-r", "300", "-gray", "-jpeg", path, os.path.join(work, "p")], check=True,
                   capture_output=True, timeout=600 + 10 * pages)
    images = sorted(os.path.join(work, name) for name in os.listdir(work) if name.endswith(".jpg"))
    flat = os.path.join(work, "flat.pdf")
    pdf_of_jpegs(images, flat, 300)
    return flat


def add_text_layer(path, out, pages):
    """`path` with a text layer made by Tesseract, written to `out`."""
    with tempfile.TemporaryDirectory(dir=OCR_TMP) as work:
        if finest_image(path) > 600:
            path = flattened(path, work, pages)
        run_ocr(path, out, pages)


def run_ocr(path, out, pages):
    command = ["ocrmypdf", "-q", "--force-ocr", "--optimize", "0", "--output-type", "pdf", "-j", str(max(1, CORES - 3)), "-l", LANGUAGE,
               "--max-image-mpixels", "600", "--invalidate-digital-signatures", path, out]
    done = subprocess.run(command, capture_output=True, timeout=1800 + 30 * pages,
                          env={**os.environ, "OMP_THREAD_LIMIT": "1", "TMPDIR": OCR_TMP})
    if done.returncode != 0:
        raise RuntimeError("ocrmypdf: " + done.stderr.decode("utf8", "replace")[-200:])


def page_count(path):
    info = subprocess.run(["pdfinfo", path], capture_output=True, timeout=60).stdout.decode("utf8", "replace")
    return next((int(line.split()[1]) for line in info.splitlines() if line.startswith("Pages:")), 0)


def hold(log, outdir, path, why):
    """Leaves a book for a better reader: logged, and listed in OUTDIR/held.lst."""
    log.write("%s\tocr=1\tpages=0\tchars=0\tseconds=0\t%s\n" % (why, path))
    log.flush()
    with open(os.path.join(outdir, "held.lst"), "ab") as later:
        later.write(os.fsencode(os.path.relpath(path, ROOT)) + b"\0")


def converter(ocr):
    options = PdfPipelineOptions()
    options.do_ocr = ocr
    # Pictures go into the Markdown itself, so that nothing needs the PDF afterwards. Scale 2 is about 144 dpi.
    options.generate_picture_images = True
    options.images_scale = 2.0
    options.accelerator_options = AcceleratorOptions(device=AcceleratorDevice.AUTO, num_threads=CORES)
    return DocumentConverter(format_options={InputFormat.PDF: PdfFormatOption(backend=PyPdfiumDocumentBackend, pipeline_options=options)})


def pdfs_under(folder):
    """Every PDF under `folder`, as a path relative to it, in a stable order."""
    found = []
    for directory, _, names in os.walk(folder):
        found += [os.path.relpath(os.path.join(directory, n), folder) for n in names if n.lower().endswith(".pdf")]
    return sorted(found)


def main():
    global ROOT, MIN_FREE_BYTES, LANGUAGE
    parser = argparse.ArgumentParser(description="Turn a folder of PDFs into Markdown for dksearch.")
    parser.add_argument("source", help="the folder of PDFs")
    parser.add_argument("out", help="the folder to write Markdown into")
    which = parser.add_mutually_exclusive_group()
    which.add_argument("--skip-scanned", action="store_true", help="only PDFs that contain text")
    which.add_argument("--only-scanned", action="store_true", help="only scanned PDFs (runs Tesseract)")
    parser.add_argument("--pages", type=int, default=sys.maxsize, help="stop each book after this page")
    parser.add_argument("--lang", default="eng", help="Tesseract language (default: eng)")
    parser.add_argument("--min-free", type=int, default=10, help="GB that must stay free on the output disk")
    args = parser.parse_args()
    ROOT, outdir = os.path.abspath(args.source), os.path.abspath(args.out)
    MIN_FREE_BYTES, LANGUAGE, last_page = args.min_free * 10**9, args.lang, args.pages
    if not os.path.isdir(ROOT):
        sys.exit("not a folder: " + ROOT)
    paths = pdfs_under(ROOT)
    os.makedirs(outdir, exist_ok=True)
    converters = {}

    def stopped(*_):
        # Asked to stop: the book under way did not crash anything.
        if os.path.exists(current):
            os.remove(current)
        os._exit(0)

    skip_scanned, only_scanned = args.skip_scanned, args.only_scanned
    suffix = "-scanned" if only_scanned else ""
    current = os.path.join(outdir, "current" + suffix)
    logname = os.path.join(outdir, "convert%s.log" % suffix)
    searchable = os.path.join(OCR_TMP, "searchable%s.pdf" % suffix)
    signal.signal(signal.SIGTERM, stopped)
    os.makedirs(OCR_TMP, exist_ok=True)
    # Books settled without an .md: crashed on, or scanned and left for later. (Failed ones are tried again.)
    settled = set()
    if os.path.exists(logname):
        with open(logname, errors="surrogateescape") as f:
            for line in f:
                fields = line.rstrip("\n").split("\t", 5)
                if len(fields) == 6 and fields[0] in ("crashed", "scanned", "held-old", "held-rough"):
                    settled.add(fields[5])
    if os.path.exists(current):
        with open(current, errors="surrogateescape") as f:
            died_on = f.read()
        if died_on and died_on not in settled:
            with open(logname, "a", errors="surrogateescape") as log:
                log.write("crashed\tocr=0\tpages=0\tchars=0\tseconds=0\t%s\n" % died_on)
            settled.add(died_on)
        os.remove(current)
    with open(logname, "a", errors="surrogateescape") as log:
        for path in paths:
            path = os.path.join(ROOT, path)
            target = os.path.join(outdir, os.path.splitext(os.path.relpath(path, ROOT))[0] + ".md")
            if os.path.exists(target) or path in settled:
                continue
            if shutil.disk_usage(outdir).free < MIN_FREE_BYTES:
                print("stopped: less than %d GB free on the output disk" % args.min_free, file=sys.stderr)
                return
            ocr = not has_text(path)
            if only_scanned and not ocr:
                continue
            if ocr and skip_scanned:
                log.write("scanned\tocr=1\tpages=0\tchars=0\tseconds=0\t%s\n" % path)
                log.flush()
                with open(os.path.join(outdir, "scanned.lst"), "ab") as later:
                    later.write(os.fsencode(os.path.relpath(path, ROOT)) + b"\0")
                continue
            year = year_in_name(path)
            if only_scanned and year is not None and year < OLDEST_YEAR:
                hold(log, outdir, path, "held-old")
                continue
            if not ocr and rough_text(path, year):
                hold(log, outdir, path, "held-rough")
                continue
            with open(current, "w", errors="surrogateescape") as f:
                f.write(path)
            start = time.monotonic()
            for attempt in (1, 2, 3):
                try:
                    source, engine = path, ocr
                    if only_scanned:
                        add_text_layer(path, searchable, page_count(path))
                        source, engine = searchable, False
                        share = real_words(searchable)
                        if share < LEAST_REAL_WORDS:
                            status, pages, text = "held-rough", 0, ""
                            break
                    if engine not in converters:
                        converters[engine] = converter(engine)
                    # A piece at a time: Docling holds everything it was given in memory, and a whole large book
                    # does not fit.
                    total = min(page_count(source), last_page)
                    parts, errors, worst, pages = [], [], "success", 0
                    for first in range(1, total + 1, PAGES_AT_ONCE):
                        upto = min(first + PAGES_AT_ONCE - 1, total)
                        result = converters[engine].convert(source, page_range=(first, upto))
                        document = result.document
                        pages += len(document.pages)
                        # Page by page: exporting several at once leaves out the break of an empty page, and every
                        # page number after it would then be wrong.
                        parts += [document.export_to_markdown(image_mode=ImageRefMode.EMBEDDED, page_no=number,
                                                              escape_html=False) for number in range(first, upto + 1)]
                        if result.status.value != "success":
                            worst = result.status.value
                            errors += [str(e) for e in result.errors]
                        del result, document
                        gc.collect()
                    text = "\n\n<!-- page break -->\n\n".join(parts)
                    status = "ok" if worst == "success" else worst
                    # Pages lost to a busy GPU are worth another go; a book with a bad page is kept as it is.
                    if status != "ok" and "out of memory" in str(errors).lower() and attempt < 3:
                        time.sleep(300)
                        continue
                    os.makedirs(os.path.dirname(target), exist_ok=True)
                    # Written under another name first: a stopped run must not leave half a book that looks finished.
                    with open(target + ".part", "w", encoding="utf-8", errors="replace") as out:
                        out.write(text)
                    os.replace(target + ".part", target)
                except Exception as error:  # one bad book must not end the run
                    pages, text = 0, ""
                    status = "failed: " + " ".join(str(error).split())[:200]
                    if "out of memory" in status.lower() and attempt < 3:
                        time.sleep(300)
                        continue
                break
            if status == "held-rough":
                hold(log, outdir, path, status)
                os.remove(searchable)
                os.remove(current)
                continue
            if os.path.exists(searchable) and only_scanned:
                os.remove(searchable)
            os.remove(current)
            log.write("%s\tocr=%d\tpages=%d\tchars=%d\tseconds=%.1f\t%s\n"
                      % (status, ocr, pages, len(text), time.monotonic() - start, path))
            log.flush()
    # The whole list has been gone through.
    open(os.path.join(outdir, "done" + suffix), "w").close()


if __name__ == "__main__":
    main()
