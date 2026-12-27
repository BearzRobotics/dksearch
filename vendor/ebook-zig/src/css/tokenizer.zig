// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! CSS tokenizer: CSS Syntax Module Level 3 §3.3 (preprocessing) and §4
//! (tokenization), https://www.w3.org/TR/css-syntax-3/. Function names follow
//! the specification's algorithm names.
//!
//! The input is preprocessed UTF-8 (see `preprocess`), so it is walked byte by
//! byte; every code point the grammar treats specially is ASCII except the
//! "non-ASCII ident code point" ranges, which are decoded where needed.
//! Nothing here can fail except allocation: CSS defines a token for any input.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Type = enum {
    ident,
    function,
    at_keyword,
    hash,
    string,
    bad_string,
    url,
    bad_url,
    delim,
    number,
    percentage,
    dimension,
    unicode_range,
    whitespace,
    cdo,
    cdc,
    colon,
    semicolon,
    comma,
    open_square,
    close_square,
    open_paren,
    close_paren,
    open_curly,
    close_curly,
};

pub const Token = struct {
    type: Type,
    /// Where the token is in the preprocessed input.
    start: u32,
    end: u32,
    /// Name or content with escapes resolved: ident, function, at-keyword,
    /// hash, string, url. The code point of a delim. The unit of a dimension.
    value: []const u8 = "",
    /// Numeric tokens: the value, and the number as written (without unit).
    number: f64 = 0,
    repr: []const u8 = "",
    /// Numeric tokens: written with no fraction or exponent.
    integer: bool = false,
    /// Hash tokens: the "id" type flag.
    id: bool = false,
    /// String and url tokens ended by the end of input (a parse error).
    unterminated: bool = false,
    /// Unicode-range tokens.
    range_start: u32 = 0,
    range_end: u32 = 0,
};

/// §3.2–3.3: decodes a stylesheet's bytes into the form the tokenizer reads.
/// UTF-8, or UTF-16 announced by a byte order mark (the two encodings EPUB
/// allows); other `@charset` labels are read as UTF-8. CR, FF and CR LF become
/// LF; NUL, lone surrogates and invalid UTF-8 become U+FFFD. The caller frees
/// the result.
pub fn preprocess(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, bytes.len);

    const le = mem.startsWith(u8, bytes, "\xff\xfe");
    if (le or mem.startsWith(u8, bytes, "\xfe\xff")) {
        const endian: std.builtin.Endian = if (le) .little else .big;
        var i: usize = 2;
        var cr = false;
        while (i + 1 < bytes.len) {
            var cp: u21 = mem.readInt(u16, bytes[i..][0..2], endian);
            i += 2;
            if (cp >= 0xd800 and cp <= 0xdbff and i + 1 < bytes.len) {
                const low = mem.readInt(u16, bytes[i..][0..2], endian);
                if (low >= 0xdc00 and low <= 0xdfff) {
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
                    i += 2;
                }
            }
            try appendFiltered(gpa, &out, cp, &cr);
        }
        if (i < bytes.len) try appendCodePoint(gpa, &out, 0xfffd);
    } else {
        var i: usize = if (mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0;
        var cr = false;
        while (i < bytes.len) {
            var cp: u21 = 0xfffd;
            var len: usize = 1;
            if (std.unicode.utf8ByteSequenceLength(bytes[i])) |n| {
                if (n <= bytes.len - i) {
                    if (std.unicode.utf8Decode(bytes[i..][0..n])) |decoded| {
                        cp = decoded;
                        len = n;
                    } else |_| {}
                }
            } else |_| {}
            i += len;
            try appendFiltered(gpa, &out, cp, &cr);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn appendFiltered(gpa: Allocator, out: *std.ArrayList(u8), cp: u21, after_cr: *bool) Allocator.Error!void {
    const skip_lf = after_cr.* and cp == '\n';
    after_cr.* = cp == '\r';
    if (skip_lf) return;
    try appendCodePoint(gpa, out, switch (cp) {
        '\r', 0x0c => '\n',
        0, 0xd800...0xdfff => 0xfffd,
        else => cp,
    });
}

fn appendCodePoint(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    // Callers pass no surrogates and nothing above U+10FFFF.
    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    try out.appendSlice(gpa, buf[0..n]);
}

pub const Tokenizer = struct {
    /// Preprocessed input; token values may point into it.
    input: []const u8,
    /// Holds values that had escapes, so it must live as long as the tokens.
    arena: Allocator,
    pos: usize = 0,
    /// §4.3.1: set only while re-reading a `unicode-range` descriptor.
    unicode_ranges: bool = false,

    /// §4.3.1 Consume a token; null at the end of input.
    pub fn next(t: *Tokenizer) Allocator.Error!?Token {
        t.consumeComments();
        if (t.pos >= t.input.len) return null;
        const start = t.pos;
        const c = t.input[t.pos];
        switch (c) {
            ' ', '\t', '\n' => {
                while (isWhitespace(t.peek(0))) t.pos += 1;
                return t.token(.whitespace, start);
            },
            '"', '\'' => return try t.consumeString(start),
            '#' => {
                if (t.identCodePoint(1) or t.validEscape(1)) {
                    t.pos += 1;
                    const id = t.startsIdent(0);
                    var tok = t.token(.hash, start);
                    tok.value = try t.consumeIdentSequence();
                    tok.id = id;
                    tok.end = @intCast(t.pos);
                    return tok;
                }
                return t.delim(start);
            },
            '(' => return t.single(.open_paren, start),
            ')' => return t.single(.close_paren, start),
            '+', '.' => return if (t.startsNumber(0)) try t.consumeNumeric(start) else t.delim(start),
            ',' => return t.single(.comma, start),
            '-' => {
                if (t.startsNumber(0)) return try t.consumeNumeric(start);
                if (t.peek(1) == '-' and t.peek(2) == '>') {
                    t.pos += 3;
                    return t.token(.cdc, start);
                }
                if (t.startsIdent(0)) return try t.consumeIdentLike(start);
                return t.delim(start);
            },
            ':' => return t.single(.colon, start),
            ';' => return t.single(.semicolon, start),
            '<' => {
                if (mem.startsWith(u8, t.input[t.pos..], "<!--")) {
                    t.pos += 4;
                    return t.token(.cdo, start);
                }
                return t.delim(start);
            },
            '@' => {
                if (t.startsIdent(1)) {
                    t.pos += 1;
                    const name = try t.consumeIdentSequence();
                    var tok = t.token(.at_keyword, start);
                    tok.value = name;
                    return tok;
                }
                return t.delim(start);
            },
            '[' => return t.single(.open_square, start),
            '\\' => return if (t.validEscape(0)) try t.consumeIdentLike(start) else t.delim(start),
            ']' => return t.single(.close_square, start),
            '{' => return t.single(.open_curly, start),
            '}' => return t.single(.close_curly, start),
            '0'...'9' => return try t.consumeNumeric(start),
            'u', 'U' => {
                if (t.unicode_ranges and t.peek(1) == '+' and (t.peek(2) == '?' or std.ascii.isHex(t.peek(2))))
                    return t.consumeUnicodeRange(start);
                return try t.consumeIdentLike(start);
            },
            else => {
                if (t.identStart(0)) return try t.consumeIdentLike(start);
                return t.delim(start);
            },
        }
    }

    fn token(t: *const Tokenizer, kind: Type, start: usize) Token {
        return .{ .type = kind, .start = @intCast(start), .end = @intCast(t.pos) };
    }

    fn single(t: *Tokenizer, kind: Type, start: usize) Token {
        t.pos += 1;
        return t.token(kind, start);
    }

    /// A delim token holding the one code point at `pos`.
    fn delim(t: *Tokenizer, start: usize) Token {
        t.pos += t.codePointLen();
        var tok = t.token(.delim, start);
        tok.value = t.input[start..t.pos];
        return tok;
    }

    /// The byte at `pos + n`, or 0 past the end (the input holds no NUL).
    fn peek(t: *const Tokenizer, n: usize) u8 {
        return if (t.pos + n < t.input.len) t.input[t.pos + n] else 0;
    }

    fn codePointLen(t: *const Tokenizer) usize {
        return std.unicode.utf8ByteSequenceLength(t.input[t.pos]) catch unreachable;
    }

    /// §4.2 ident-start code point, at byte offset `n`.
    fn identStart(t: *const Tokenizer, n: usize) bool {
        const c = t.peek(n);
        if (c < 0x80) return std.ascii.isAlphabetic(c) or c == '_';
        const at = t.pos + n;
        const len = std.unicode.utf8ByteSequenceLength(c) catch return false;
        const cp = std.unicode.utf8Decode(t.input[at..][0..len]) catch return false;
        return switch (cp) {
            0xb7, 0xc0...0xd6, 0xd8...0xf6, 0xf8...0x37d, 0x37f...0x1fff, 0x200c, 0x200d, 0x203f, 0x2040 => true,
            0x2070...0x218f, 0x2c00...0x2fef, 0x3001...0xd7ff, 0xf900...0xfdcf, 0xfdf0...0xfffd => true,
            else => cp >= 0x10000,
        };
    }

    fn identCodePoint(t: *const Tokenizer, n: usize) bool {
        const c = t.peek(n);
        return std.ascii.isDigit(c) or c == '-' or t.identStart(n);
    }

    /// §4.3.8.
    fn validEscape(t: *const Tokenizer, n: usize) bool {
        return t.peek(n) == '\\' and t.peek(n + 1) != '\n';
    }

    /// §4.3.9.
    fn startsIdent(t: *const Tokenizer, n: usize) bool {
        if (t.peek(n) == '-') return t.identStart(n + 1) or t.peek(n + 1) == '-' or t.validEscape(n + 1);
        return t.identStart(n) or t.validEscape(n);
    }

    /// §4.3.10.
    fn startsNumber(t: *const Tokenizer, n: usize) bool {
        var i = n;
        if (t.peek(i) == '+' or t.peek(i) == '-') i += 1;
        if (t.peek(i) == '.') i += 1;
        return std.ascii.isDigit(t.peek(i));
    }

    /// §4.3.2.
    fn consumeComments(t: *Tokenizer) void {
        while (t.peek(0) == '/' and t.peek(1) == '*') {
            t.pos = if (mem.indexOfPos(u8, t.input, t.pos + 2, "*/")) |i| i + 2 else t.input.len;
        }
    }

    /// §4.3.7; `pos` is just after the backslash.
    fn consumeEscape(t: *Tokenizer, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (t.pos >= t.input.len) return appendCodePoint(t.arena, out, 0xfffd);
        if (!std.ascii.isHex(t.input[t.pos])) {
            const len = t.codePointLen();
            try out.appendSlice(t.arena, t.input[t.pos..][0..len]);
            t.pos += len;
            return;
        }
        var cp: u32 = 0;
        var digits: usize = 0;
        while (digits < 6 and std.ascii.isHex(t.peek(0))) : (digits += 1) {
            cp = cp * 16 + (std.fmt.charToDigit(t.input[t.pos], 16) catch unreachable);
            t.pos += 1;
        }
        if (isWhitespace(t.peek(0))) t.pos += 1;
        const valid = cp != 0 and cp <= 0x10ffff and !(cp >= 0xd800 and cp <= 0xdfff);
        try appendCodePoint(t.arena, out, if (valid) @intCast(cp) else 0xfffd);
    }

    /// §4.3.12. Returns a slice of the input when there is no escape.
    fn consumeIdentSequence(t: *Tokenizer) Allocator.Error![]const u8 {
        const start = t.pos;
        var out: std.ArrayList(u8) = .empty;
        var copied = false;
        while (t.pos < t.input.len) {
            if (t.identCodePoint(0)) {
                const len = t.codePointLen();
                if (copied) try out.appendSlice(t.arena, t.input[t.pos..][0..len]);
                t.pos += len;
            } else if (t.validEscape(0)) {
                if (!copied) try out.appendSlice(t.arena, t.input[start..t.pos]);
                copied = true;
                t.pos += 1;
                try t.consumeEscape(&out);
            } else break;
        }
        return if (copied) out.items else t.input[start..t.pos];
    }

    /// §4.3.5.
    fn consumeString(t: *Tokenizer, start: usize) Allocator.Error!Token {
        const quote = t.input[t.pos];
        t.pos += 1;
        const first = t.pos;
        var out: std.ArrayList(u8) = .empty;
        var copied = false;
        var unterminated = true;
        var end = t.input.len;
        while (t.pos < t.input.len) {
            const c = t.input[t.pos];
            if (c == quote) {
                end = t.pos;
                t.pos += 1;
                unterminated = false;
                break;
            }
            if (c == '\n') return t.token(.bad_string, start);
            if (c == '\\') {
                if (!copied) try out.appendSlice(t.arena, t.input[first..t.pos]);
                copied = true;
                t.pos += 1;
                if (t.pos >= t.input.len) break;
                if (t.input[t.pos] == '\n') t.pos += 1 else try t.consumeEscape(&out);
                continue;
            }
            if (copied) try out.append(t.arena, c);
            t.pos += 1;
        }
        var tok = t.token(.string, start);
        tok.value = if (copied) out.items else t.input[first..end];
        tok.unterminated = unterminated;
        return tok;
    }

    /// §4.3.3 and §4.3.13.
    fn consumeNumeric(t: *Tokenizer, start: usize) Allocator.Error!Token {
        var integer = true;
        if (t.peek(0) == '+' or t.peek(0) == '-') t.pos += 1;
        while (std.ascii.isDigit(t.peek(0))) t.pos += 1;
        if (t.peek(0) == '.' and std.ascii.isDigit(t.peek(1))) {
            integer = false;
            t.pos += 1;
            while (std.ascii.isDigit(t.peek(0))) t.pos += 1;
        }
        if (t.peek(0) == 'e' or t.peek(0) == 'E') {
            const sign: usize = if (t.peek(1) == '+' or t.peek(1) == '-') 1 else 0;
            if (std.ascii.isDigit(t.peek(1 + sign))) {
                integer = false;
                t.pos += 1 + sign;
                while (std.ascii.isDigit(t.peek(0))) t.pos += 1;
            }
        }
        const repr = t.input[start..t.pos];
        // The text matches Zig's float syntax; huge exponents give infinity.
        const number = std.fmt.parseFloat(f64, repr) catch unreachable;
        var tok: Token = .{ .type = .number, .start = @intCast(start), .end = 0, .number = number, .repr = repr, .integer = integer };
        if (t.startsIdent(0)) {
            tok.type = .dimension;
            tok.value = try t.consumeIdentSequence();
        } else if (t.peek(0) == '%') {
            tok.type = .percentage;
            t.pos += 1;
        }
        tok.end = @intCast(t.pos);
        return tok;
    }

    /// §4.3.4.
    fn consumeIdentLike(t: *Tokenizer, start: usize) Allocator.Error!Token {
        const name = try t.consumeIdentSequence();
        var kind: Type = .ident;
        if (t.peek(0) == '(') {
            t.pos += 1;
            kind = .function;
            if (std.ascii.eqlIgnoreCase(name, "url")) {
                var i: usize = 0;
                while (isWhitespace(t.peek(i))) i += 1;
                if (t.peek(i) != '"' and t.peek(i) != '\'') return t.consumeUrl(start);
                // Leave one white-space token before the quoted string.
                if (i > 1) t.pos += i - 1;
            }
        }
        var tok = t.token(kind, start);
        tok.value = name;
        return tok;
    }

    /// §4.3.6; `pos` is just after `url(`.
    fn consumeUrl(t: *Tokenizer, start: usize) Allocator.Error!Token {
        var out: std.ArrayList(u8) = .empty;
        while (isWhitespace(t.peek(0))) t.pos += 1;
        var unterminated = true;
        while (t.pos < t.input.len) {
            const c = t.input[t.pos];
            switch (c) {
                ')' => {
                    t.pos += 1;
                    unterminated = false;
                    break;
                },
                ' ', '\t', '\n' => {
                    while (isWhitespace(t.peek(0))) t.pos += 1;
                    if (t.pos >= t.input.len) break;
                    if (t.input[t.pos] != ')') return t.badUrl(start);
                },
                '"', '\'', '(', 1...8, 0x0b, 0x0e...0x1f, 0x7f => return t.badUrl(start),
                '\\' => {
                    if (!t.validEscape(0)) return t.badUrl(start);
                    t.pos += 1;
                    try t.consumeEscape(&out);
                },
                else => {
                    try out.append(t.arena, c);
                    t.pos += 1;
                },
            }
        }
        var tok = t.token(.url, start);
        tok.value = out.items;
        tok.unterminated = unterminated;
        return tok;
    }

    /// §4.3.15.
    fn badUrl(t: *Tokenizer, start: usize) Token {
        while (t.pos < t.input.len) {
            if (t.input[t.pos] == ')') {
                t.pos += 1;
                break;
            }
            if (t.validEscape(0)) {
                // An escape is consumed whole, so that an escaped ")" or an
                // escaped backslash before one is not taken for the end
                // (CSS-17). A hex escape is up to six digits and a space.
                t.pos += 1;
                var n: usize = 0;
                while (n < 6 and std.ascii.isHex(t.peek(0))) : (n += 1) t.pos += 1;
                if (n == 0) {
                    if (t.pos < t.input.len) t.pos += 1;
                } else if (isWhitespace(t.peek(0))) t.pos += 1;
            } else t.pos += 1;
        }
        return t.token(.bad_url, start);
    }

    /// §4.3.14.
    fn consumeUnicodeRange(t: *Tokenizer, start: usize) Token {
        t.pos += 2;
        var low: u32 = 0;
        var high: u32 = 0;
        var n: usize = 0;
        var wildcard = false;
        while (n < 6 and std.ascii.isHex(t.peek(0))) : (n += 1) {
            low = low * 16 + (std.fmt.charToDigit(t.input[t.pos], 16) catch unreachable);
            t.pos += 1;
        }
        high = low;
        while (n < 6 and t.peek(0) == '?') : (n += 1) {
            wildcard = true;
            low *= 16;
            high = high * 16 + 15;
            t.pos += 1;
        }
        if (!wildcard and t.peek(0) == '-' and std.ascii.isHex(t.peek(1))) {
            t.pos += 1;
            high = 0;
            var m: usize = 0;
            while (m < 6 and std.ascii.isHex(t.peek(0))) : (m += 1) {
                high = high * 16 + (std.fmt.charToDigit(t.input[t.pos], 16) catch unreachable);
                t.pos += 1;
            }
        }
        var tok = t.token(.unicode_range, start);
        tok.range_start = low;
        tok.range_end = high;
        return tok;
    }
};

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

const testing = std.testing;

test "preprocessing" {
    const out = try preprocess(testing.allocator, "\xef\xbb\xbfa\r\nb\rc\x0cd\x00\xff");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\nb\nc\nd\u{fffd}\u{fffd}", out);
    const wide = try preprocess(testing.allocator, "\xff\xfea\x00\x3d\xd8\x00\xde\x00\xd8");
    defer testing.allocator.free(wide);
    try testing.expectEqualStrings("a\u{1f600}\u{fffd}", wide);
}

test "a token of each awkward kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var t: Tokenizer = .{ .input = "#\\31 a url( x.png ) url('y') -2.5e1px 'z", .arena = arena.allocator() };
    const hash = (try t.next()).?;
    try testing.expectEqualStrings("1a", hash.value);
    try testing.expect(hash.id);
    _ = try t.next();
    try testing.expectEqualStrings("x.png", (try t.next()).?.value);
    _ = try t.next();
    try testing.expectEqual(Type.function, (try t.next()).?.type);
    try testing.expectEqualStrings("y", (try t.next()).?.value);
    _ = try t.next();
    _ = try t.next();
    const dimension = (try t.next()).?;
    try testing.expectEqual(@as(f64, -25), dimension.number);
    try testing.expectEqualStrings("px", dimension.value);
    _ = try t.next();
    try testing.expect((try t.next()).?.unterminated);
    try testing.expect((try t.next()) == null);
}

test "a bad url ends at the first ) that is not escaped (CSS-17)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // `\\` is an escaped backslash, so the `)` after it ends the url; `\)` is
    // an escaped `)`; `\29 ` is a hex escape of one (and its space). The
    // numbers are the tokens: the bad url, a space and `x` (or `y`).
    const cases = [_]struct { []const u8, usize }{
        .{ "url(a\"b\\\\) x", 3 },
        .{ "url(a\"b\\) x) y", 3 },
        .{ "url(a\"b\\29 ) x", 3 },
        .{ "url(a\"b\\", 1 },
    };
    for (cases) |c| {
        var t: Tokenizer = .{ .input = c[0], .arena = arena.allocator() };
        const first = (try t.next()).?;
        try testing.expectEqual(Type.bad_url, first.type);
        var n: usize = 1;
        while (try t.next()) |_| n += 1;
        try testing.expectEqual(c[1], n);
    }
}
