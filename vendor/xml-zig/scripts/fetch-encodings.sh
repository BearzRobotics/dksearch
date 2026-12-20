#!/bin/sh
# Downloads the WHATWG Encoding Standard files that scripts/gen-encodings.py reads into DIR, which
# must not exist or must be empty (use a fresh directory: downloaded files are untrusted data).
# Then: python3 -I scripts/gen-encodings.py DIR > src/encoding_data.zig
# Licence of the downloaded files: CC BY 4.0 (https://encoding.spec.whatwg.org/#ipr); see NOTICE.
set -e
dir=${1:?usage: fetch-encodings.sh DIR}
mkdir -p "$dir"
[ -z "$(ls -A "$dir")" ] || { echo "$dir is not empty" >&2; exit 1; }
base=https://encoding.spec.whatwg.org
curl -sSfL "$base/encodings.json" -o "$dir/encodings.json"
for n in ibm866 iso-8859-2 iso-8859-3 iso-8859-4 iso-8859-5 iso-8859-6 iso-8859-7 iso-8859-8 \
    iso-8859-10 iso-8859-13 iso-8859-14 iso-8859-15 iso-8859-16 koi8-r koi8-u macintosh \
    windows-874 windows-1250 windows-1251 windows-1252 windows-1253 windows-1254 windows-1255 \
    windows-1256 windows-1257 windows-1258 x-mac-cyrillic jis0208 jis0212; do
    curl -sSfL "$base/index-$n.txt" -o "$dir/index-$n.txt"
done
