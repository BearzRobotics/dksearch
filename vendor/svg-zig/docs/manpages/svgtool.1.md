# svgtool(1)

## NAME

svgtool - read, rewrite and draw SVG files

## SYNOPSIS

    svgtool roundtrip FILE...
    svgtool format IN OUT
    svgtool render IN OUT.png [-w PIXELS] [-h PIXELS] [-s SCALE] [-b COLOUR] [-a NAME=FAMILY]... [-R ROOT]
    svgtool clean IN OUT [--keep-foreign] [--keep-links]
    svgtool compare A.png B.png

## DESCRIPTION

**roundtrip** reads each file, writes it, reads that and checks that writing it again gives the same bytes.

**format** rewrites a file; an output name ending `.svgz` is compressed.

**render** draws to PNG. **-w** and **-h** fit to that size, **-s** multiplies the file's own size, **-b** fills
behind the drawing, **-a** makes a font name in the file mean an installed family. Fonts come from
`/usr/share/fonts`, `/usr/local/share/fonts` and the file's own `@font-face` rules. Pictures, fonts and other SVG
files that the file names are read from its own folder and below; **-R** lets them be anywhere under ROOT, which
must hold the file.

**clean** removes what could run or fetch from outside: scripts, event handlers, outside references and animation.
Other programs' data, Inkscape's among it, goes too unless **--keep-foreign**.

**compare** prints the percentage of pixels that clearly differ.

## EXIT STATUS

0 on success, 1 if a round trip failed, 2 on any other error.
