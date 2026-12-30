#!/bin/sh
# Renders the W3C SVG 1.1 test suite and measures each picture against its reference.
# usage: w3c.sh SUITE_DIR OUT_DIR
# SUITE_DIR is the unpacked suite (https://www.w3.org/Graphics/SVG/Test/20110816/), holding svg/ and png/.
# OUT_DIR gets the pictures and results.tsv: name, percentage of pixels that differ.
# The references were made with fonts and renderers of their day, so a difference is a place to look, not a
# failure, and a low number is not a pass.
set -u
tool="$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/svgtool"
suite=$1
out=$2
mkdir -p "$out"
: > "$out/results.tsv"
for file in "$suite"/svg/*.svg "$suite"/svg/*.svgz; do
    [ -f "$file" ] || continue
    name=$(basename "$file")
    name=${name%.svg*}
    ref="$suite/png/$name.png"
    [ -f "$ref" ] || continue
    if ! timeout 20 "$tool" render "$file" "$out/$name.png" -w 480 -b white -a SVGFreeSansASCII=FreeSans -R "$suite" 2> "$out/$name.log"; then
        printf '%s\t%s\n' "$name" error >> "$out/results.tsv"
        continue
    fi
    rm -f "$out/$name.log"
    share=$("$tool" compare "$out/$name.png" "$ref" 2>/dev/null) || share=size
    printf '%s\t%s\n' "$name" "$share" >> "$out/results.tsv"
done
awk -F'\t' '{n++; if ($2 == "error") e++; else if ($2 == "size") s++; else { if ($2 < 1) a++; else if ($2 < 5) b++; else c++ } }
    END { printf "%d tests: %d under 1%%, %d under 5%%, %d over, %d of another size, %d not drawn\n", n, a, b, c, s, e }' "$out/results.tsv"
