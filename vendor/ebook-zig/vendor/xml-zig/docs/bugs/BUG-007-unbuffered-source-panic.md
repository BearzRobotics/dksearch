# BUG-007: A source with a zero-length buffer panics

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (4d472eb)
- **Location:** `src/reader.zig:218-225` (`peekRaw`), `:372`

## Problem

`peek(1)` requires `buffer.len >= 1`. `std.Io.Reader` allows an empty buffer, as in an unbuffered file reader (`file.reader(io, &.{})`) or `std.Io.Reader.failing`. The parser then hits an assertion inside std instead of returning an error. The requirement is not stated on `Reader.init`. The README says it "reads from any `std.Io.Reader`".

## Evidence

`Reader.init` over `std.Io.Reader.failing`, then `next()`:

    panic: reached unreachable code
    std/Io/Reader.zig:1440 defaultRebase, called from reader.zig:220 peekRaw

## Suggested fix

Document the one-byte minimum and assert it in `init` with a clear message, or return an error. Alternatively, buffer one byte inside the parser.

## Effect of the fix on existing behaviour

None for buffered sources.
