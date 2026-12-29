#!/usr/bin/env python3
"""Chant (.gabc) and scores MuseScore opens (.musicxml, .mscz) as SVG, in one column or several.

    score2svg.py [--columns N] [--paper letter|half|a4] [--out FOLDER] file...

Chant is engraved by Gregorio and LuaLaTeX, other scores by MuseScore (an AppImage in your home folder, or `mscore`
on the path). Each file gives NAME-1.svg, NAME-2.svg ... one a sheet, and NAME.pdf. The music is set to the width of a
column and fills the columns from left to right. A .gabc file can hold TeX of its own, which is run: use files you
trust (shell escape is off)."""
import argparse, glob, os, re, shutil, subprocess, sys, tempfile

PAPERS = {"letter": (8.5, 11.0), "half": (5.5, 8.5), "a4": (8.27, 11.69)}
MARGIN, GUTTER = 0.5, 0.3


def run(args, cwd):
    done = subprocess.run(args, cwd=cwd, capture_output=True, text=True, errors="replace", timeout=600)
    if done.returncode:
        sys.exit(f"{os.path.basename(args[0])} failed:\n{(done.stdout + done.stderr)[-1500:]}")
    return done.stdout


def pages(pdf, cwd):
    return int(re.search(r"Pages:\s+(\d+)", run(["pdfinfo", pdf], cwd))[1])


def chant(source, work, width, height):
    shutil.copy(source, os.path.join(work, "score.gabc"))
    run(["gregorio", "-o", "score.gtex", "score.gabc"], work)
    text = open(source, encoding="utf-8").read()
    name = re.search(r"(?m)^\s*name\s*:\s*([^;]*);", text)
    # A score that opens with a verse number gets no large initial.
    if re.search(r"%%\s*(\([^)]*\)\s*)*\d", text):
        heading_initial = "\\gresetinitiallines{0}\n"
    else:
        heading_initial = ""
    title = re.sub(r"[\\{}$&#^_%~]", " ", name[1]).strip() if name else ""
    heading = f"\\begin{{center}}\\large {title}\\end{{center}}\n" if title else ""
    heading += heading_initial
    with open(os.path.join(work, "column.tex"), "w", encoding="utf-8") as f:
        f.write("\\documentclass{article}\n\\usepackage[paperwidth=%.3fin,paperheight=%.3fin,left=0.05in,right=0.12in,top=0.05in,bottom=0.05in]{geometry}\n"
                "\\usepackage{fontspec}\n\\usepackage[autocompile=false]{gregoriotex}\n\\pagestyle{empty}\n\\parindent=0pt\n"
                "\\begin{document}\n%s\\input{score.gtex}\n\\end{document}\n" % (width, height, heading))
    run(["lualatex", "--no-shell-escape", "--interaction=nonstopmode", "--halt-on-error", "column.tex"], work)
    return "column.pdf"


def musescore():
    found = sorted(glob.glob(os.path.expanduser("~/MuseScore*.AppImage"))) or [shutil.which("mscore") or shutil.which("musescore")]
    if not found[-1]:
        sys.exit("MuseScore was not found")
    return ([] if os.environ.get("DISPLAY") else ["xvfb-run", "-a"]) + [found[-1]]


def modern(source, work, width, height):
    copy = "score" + os.path.splitext(source)[1]
    shutil.copy(source, os.path.join(work, copy))
    style = {"pageWidth": width, "pageHeight": height, "pagePrintableWidth": width - 0.1}
    # No page numbers or indent in a column, and room between syllables.
    style.update({"showPageNumber": 0, "enableIndentationOnFirstSystem": 0, "lyricsMinTopDistance": 2, "lyricsDashMinLength": 0.6, "minNoteDistance": 1.0})
    for side in ("Even", "Odd"):
        style.update({f"page{side}LeftMargin": 0.05, f"page{side}TopMargin": 0.05, f"page{side}BottomMargin": 0.05})
    with open(os.path.join(work, "column.mss"), "w", encoding="utf-8") as f:
        f.write('<?xml version="1.0" encoding="UTF-8"?>\n<museScore version="4.70"><Style>%s</Style></museScore>\n'
                % "".join(f"<{k}>{v:.3f}</{k}>" for k, v in style.items()))
    run(musescore() + ["-S", "column.mss", "-o", "column.pdf", copy], work)
    return "column.pdf"


def sheets(column_pdf, work, columns, paper, width, height):
    """Sets the column-sized pages side by side on the paper and returns the PDF of the sheets."""
    total = pages(column_pdf, work)
    body = []
    for first in range(1, total + 1, columns):
        cells = [f"\\includegraphics[page={n},width={width:.3f}in]{{{column_pdf}}}" for n in range(first, min(first + columns, total + 1))]
        cells += [f"\\hspace{{{width:.3f}in}}"] * (columns - len(cells))
        body.append("\\noindent " + f"\\hspace{{{GUTTER}in}}".join(cells))
    with open(os.path.join(work, "sheets.tex"), "w", encoding="utf-8") as f:
        f.write("\\documentclass{article}\n\\usepackage[paperwidth=%sin,paperheight=%sin,margin=%sin]{geometry}\n\\usepackage{graphicx}\n"
                "\\pagestyle{empty}\n\\topskip=0pt\n\\begin{document}\n%s\n\\end{document}\n" % (*paper, MARGIN, "\\newpage\n".join(body)))
    run(["lualatex", "--no-shell-escape", "--interaction=nonstopmode", "--halt-on-error", "sheets.tex"], work)
    return "sheets.pdf"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--columns", type=int, default=1, choices=range(1, 5))
    p.add_argument("--paper", default="letter", choices=PAPERS)
    p.add_argument("--out", default=".")
    p.add_argument("files", nargs="+")
    a = p.parse_args()
    paper = PAPERS[a.paper]
    width = (paper[0] - 2 * MARGIN - (a.columns - 1) * GUTTER) / a.columns
    height = paper[1] - 2 * MARGIN - 0.2
    os.makedirs(a.out, exist_ok=True)
    for source in a.files:
        stem, ext = os.path.splitext(os.path.basename(source))
        with tempfile.TemporaryDirectory() as work:
            column = (chant if ext.lower() == ".gabc" else modern)(os.path.abspath(source), work, width, height)
            whole = sheets(column, work, a.columns, paper, width, height)
            shutil.copy(os.path.join(work, whole), os.path.join(a.out, stem + ".pdf"))
            for n in range(1, pages(whole, work) + 1):
                out = os.path.join(os.path.abspath(a.out), f"{stem}-{n}.svg")
                run(["pdftocairo", "-svg", "-f", str(n), "-l", str(n), whole, out], work)
                print(os.path.join(a.out, f"{stem}-{n}.svg"))


if __name__ == "__main__":
    main()
