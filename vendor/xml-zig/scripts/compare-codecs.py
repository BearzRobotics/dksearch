#!/usr/bin/env -S python3 -I
"""Checks the reader's decoders against the WHATWG index files and against Python's codecs.

Usage: python3 -I scripts/compare-codecs.py INDEX_DIR XML_PARSE [WORKDIR]

INDEX_DIR is a directory filled by scripts/fetch-encodings.sh; XML_PARSE is a built
`zig build cli` binary (zig-out/bin/xml-parse); WORKDIR (default: a new temporary directory) is
where the small documents are written.

For every single-byte encoding (all 128 bytes from 0x80, one document each), and for Shift_JIS and
EUC-JP (every lead and trail byte pair, and every 0x8F sequence), the text that `xml-parse text`
reads from a document is compared with what the Encoding Standard's decoder gives, written here
again from the standard's algorithm and the index files (a pointer the index lacks, or a byte the
algorithm refuses, must be an error in the reader). A sequence is "XML-valid" if the decoded
character is an XML Char (all but a few C0 controls are).

Then the standard's results are compared with Python's codecs (strict), and the differences are
printed. They are expected: Python's tables are other mappings (the exact list is in
docs/decisions/0003-more-input-encodings.md). Exits 1 if the reader differs from the standard.
"""
import concurrent.futures
import os
import re
import subprocess
import sys
import tempfile

SINGLE = {
    "ibm866": ("ibm866", "cp866"), "iso-8859-2": ("iso-8859-2", "iso8859_2"),
    "iso-8859-3": ("iso-8859-3", "iso8859_3"), "iso-8859-4": ("iso-8859-4", "iso8859_4"),
    "iso-8859-5": ("iso-8859-5", "iso8859_5"), "iso-8859-6": ("iso-8859-6", "iso8859_6"),
    "iso-8859-7": ("iso-8859-7", "iso8859_7"), "iso-8859-8": ("iso-8859-8", "iso8859_8"),
    "iso-8859-8-i": ("iso-8859-8", "iso8859_8"),
    "iso-8859-10": ("iso-8859-10", "iso8859_10"), "iso-8859-13": ("iso-8859-13", "iso8859_13"),
    "iso-8859-14": ("iso-8859-14", "iso8859_14"), "iso-8859-15": ("iso-8859-15", "iso8859_15"),
    "iso-8859-16": ("iso-8859-16", "iso8859_16"), "koi8-r": ("koi8-r", "koi8_r"),
    "koi8-u": ("koi8-u", "koi8_u"), "macintosh": ("macintosh", "mac_roman"),
    "windows-874": ("windows-874", "cp874"), "windows-1250": ("windows-1250", "cp1250"),
    "windows-1251": ("windows-1251", "cp1251"), "windows-1252": ("windows-1252", "cp1252"),
    "windows-1253": ("windows-1253", "cp1253"), "windows-1254": ("windows-1254", "cp1254"),
    "windows-1255": ("windows-1255", "cp1255"), "windows-1256": ("windows-1256", "cp1256"),
    "windows-1257": ("windows-1257", "cp1257"), "windows-1258": ("windows-1258", "cp1258"),
    "x-mac-cyrillic": ("x-mac-cyrillic", "mac_cyrillic"),
}


def read_index(d, name):
    entries = {}
    with open(os.path.join(d, "index-%s.txt" % name), encoding="utf-8") as f:
        for line in f:
            m = re.match(r"\s*(\d+)\t0x([0-9A-Fa-f]+)\t", line)
            if m:
                entries[int(m.group(1))] = int(m.group(2), 16)
    return entries


def is_xml_char(cp):
    return cp in (0x9, 0xA, 0xD) or 0x20 <= cp <= 0xD7FF or 0xE000 <= cp <= 0xFFFD or 0x10000 <= cp <= 0x10FFFF


# --- the standard's decoders, for the byte sequences of interest (None: an error)

def sjis(index, seq):
    b = seq[0]
    if b <= 0x80:
        return b
    if 0xA1 <= b <= 0xDF:
        return 0xFF61 - 0xA1 + b
    if 0x81 <= b <= 0x9F or 0xE0 <= b <= 0xFC:
        if len(seq) < 2:
            return None
        t = seq[1]
        if not (0x40 <= t <= 0x7E or 0x80 <= t <= 0xFC):
            return None
        ptr = (b - (0x81 if b < 0xA0 else 0xC1)) * 188 + t - (0x40 if t < 0x7F else 0x41)
        if 8836 <= ptr <= 10715:
            return 0xE000 - 8836 + ptr
        return index.get(ptr)
    return None


def eucjp(j0208, j0212, seq):
    b = seq[0]
    if b < 0x80:
        return b
    if b == 0x8E:
        if len(seq) > 1 and 0xA1 <= seq[1] <= 0xDF:
            return 0xFF61 - 0xA1 + seq[1]
        return None
    sup = b == 0x8F
    if sup:
        seq = seq[1:]
        if not seq:
            return None
    lead = seq[0]
    if not (0xA1 <= lead <= 0xFE) or len(seq) < 2 or not (0xA1 <= seq[1] <= 0xFE):
        return None
    ptr = (lead - 0xA1) * 94 + seq[1] - 0xA1
    return (j0212 if sup else j0208).get(ptr)


class Runner:
    def __init__(self, exe, work):
        self.exe, self.work = exe, work

    def run(self, key, label, raw):
        """Text read from a document of `raw` bytes declared as `label`, or None if refused."""
        path = os.path.join(self.work, key)
        with open(path, "wb") as f:
            f.write(b"<?xml version='1.0' encoding='" + label.encode() + b"'?><a>" + raw + b"</a>")
        p = subprocess.run([self.exe, "text", path], capture_output=True)
        os.unlink(path)
        if p.returncode != 0:
            return None
        return p.stdout.decode("utf-8")


def main(d, exe, work):
    r = Runner(exe, work)
    bad = 0
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4)

    def check(what, got, want):
        nonlocal bad
        if got != want:
            bad += 1
            if bad < 40:
                print("MISMATCH", what, "reader:", repr(got), "standard:", repr(want))

    # Single-byte encodings.
    print("single-byte encodings: reader vs the standard's index, then the standard vs Python")
    for name, (index_name, pycodec) in SINGLE.items():
        idx = read_index(d, index_name)
        futs = {}
        for b in range(0x80, 0x100):
            futs[b] = pool.submit(r.run, "s%s_%02x" % (name, b), name, bytes([b]))
        diffs = []
        for b in range(0x80, 0x100):
            want = chr(idx[b - 0x80]) if (b - 0x80) in idx and is_xml_char(idx[b - 0x80]) else None
            check("%s 0x%02X" % (name, b), futs[b].result(), want)
            try:
                py = bytes([b]).decode(pycodec)
            except UnicodeDecodeError:
                py = None
            std = chr(idx[b - 0x80]) if (b - 0x80) in idx else None
            if py != std:
                diffs.append("0x%02X: standard %s, python %s" % (
                    b, "U+%04X" % ord(std) if std else "undefined", "U+%04X" % ord(py) if py else "undefined"))
        # ASCII half: every byte but the C0 controls and the markup the test document needs.
        ascii_bytes = bytes(b for b in range(0x20, 0x7F) if b not in (0x26, 0x3C))
        check(name + " ASCII", r.run("a" + name, name, ascii_bytes), ascii_bytes.decode("ascii"))
        print("  %-15s Python's %s differs at: %s" % (name, pycodec, "; ".join(diffs) if diffs else "nowhere"))

    # Shift_JIS and EUC-JP.
    j0208, j0212 = read_index(d, "jis0208"), read_index(d, "jis0212")

    def sweep(label, pycodec, decode, seqs):
        """Valid sequences all in one document (per lead byte), the rest one document each."""
        print("%s: %d sequences" % (label, len(seqs)))
        valid, invalid = {}, []
        for s in seqs:
            cp = decode(s)
            if cp is not None and is_xml_char(cp) and cp not in (0x3C, 0x26):
                valid.setdefault(s[0], []).append((s, cp))
            else:
                invalid.append(s)
        futs = []
        for lead, items in valid.items():
            raw = b"".join(s for s, _ in items)
            want = "".join(chr(cp) for _, cp in items)
            futs.append(("%s valid lead 0x%02X" % (label, lead), pool.submit(r.run, "v%s%02x" % (label, lead), label, raw), want))
        for i, s in enumerate(invalid):
            futs.append(("%s invalid %s" % (label, s.hex()), pool.submit(r.run, "i%s%d" % (label, i), label, s), None))
        for what, fut, want in futs:
            check(what, fut.result(), want)
        # Against Python.
        diffs = []
        for lead, items in valid.items():
            for s, cp in items:
                try:
                    py = s.decode(pycodec)
                except UnicodeDecodeError:
                    py = None
                if py != chr(cp):
                    diffs.append((s, cp, py))
        for s in invalid:
            try:
                py = s.decode(pycodec)
            except UnicodeDecodeError:
                continue
            if len(s) == 1 or len(py) == 1:
                diffs.append((s, None, py))
        print("  standard vs Python's %s: %d differences" % (pycodec, len(diffs)))
        shown = {}
        for s, cp, py in diffs:
            kind = "reader refuses, python gives %s" % ("U+%04X" % ord(py) if py else "-") if cp is None else \
                "standard U+%04X, python %s" % (cp, "U+%04X" % ord(py) if py else "error")
            shown.setdefault(kind.split(",")[0].split(" U+")[0], []).append((s.hex(), kind))
        for k, v in shown.items():
            print("   %s: %d, e.g. %s" % (k, len(v), "; ".join("%s %s" % x for x in v[:6])))

    # Single bytes, and pairs whose first byte can start one (a first byte that is a whole
    # character makes the second a new character: nothing to test).
    seqs = [bytes([b]) for b in range(0x20, 0x100)]
    for lead in list(range(0x81, 0xA0)) + list(range(0xE0, 0xFD)):
        seqs.extend(bytes([lead, t]) for t in range(256))
    sweep("Shift_JIS", "shift_jis", lambda s: sjis(j0208, s), seqs)

    eseqs = [bytes([b]) for b in range(0x20, 0x100)]
    for lead in range(0x80, 0x100):
        if lead != 0x8F:
            eseqs.extend(bytes([lead, t]) for t in range(256))
    for lead2 in range(0x100):
        if 0xA1 <= lead2 <= 0xFE:
            eseqs.extend(bytes([0x8F, lead2, t]) for t in range(256))
        else:
            eseqs.append(bytes([0x8F, lead2, 0xA1]))
    sweep("EUC-JP", "euc_jp", lambda s: eucjp(j0208, j0212, s), eseqs)
    pool.shutdown()
    print("reader differs from the standard in %d places" % bad)
    return 1 if bad else 0


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    work = sys.argv[3] if len(sys.argv) == 4 else tempfile.mkdtemp(prefix="xml-zig-codecs-")
    os.makedirs(work, exist_ok=True)
    sys.exit(main(sys.argv[1], sys.argv[2], work))
