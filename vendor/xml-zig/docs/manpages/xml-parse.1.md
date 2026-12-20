# NAME

xml-parse - check an XML file, list its events, or extract its text

# SYNOPSIS

    xml-parse [OPTION...] check FILE...

    xml-parse [OPTION...] events FILE

    xml-parse [OPTION...] text FILE

    xml-parse --help | -h

# DESCRIPTION

A small command line over the xml-zig library. It reads each file as a stream, so the size of a file does not matter for memory. Built with `zig build cli` as `zig-out/bin/xml-parse`.

# OPTIONS

The limits of the library apply, with its defaults: a text run, attribute value, comment or CDATA section of more than 16 MiB, or nesting deeper than 256 levels, is `LimitExceeded` ("longer than the configured limit") even in a well-formed file. The options go before the command, and each takes a number.

--max-token-bytes N

The longest token, in bytes (default 16777216).

--max-depth N

The deepest nesting of elements (default 256).

--max-input-bytes N

The most bytes read from a file, 0 for no limit (default 0).

# COMMANDS

check

Reads each FILE and prints `FILE:LINE:COLUMN: message: Error` for the ones that are not well-formed (just `FILE: Error` for one that cannot be opened or read, with the error of the file system, such as `IsDir`). Exit status is 1 if any is not.

events

Prints one line per event: `start NAME (N attributes)`, `end NAME`, the kind of every other event.

text

Writes the character data (text and CDATA) of FILE to standard output.

# EXIT STATUS

0 on success; 1 if a file is not well-formed or cannot be read, or the output cannot be written; 2 for a usage error, including `check` with no files and extra arguments to `events` or `text`.

# SEE ALSO

xml-zig(3)

