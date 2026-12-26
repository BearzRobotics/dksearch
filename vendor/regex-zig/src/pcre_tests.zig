// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tests of the `.pcre` dialect. The expected results are those of
//! `grep -P` 3.12 with PCRE2 10.46, except where a comment says otherwise.

const std = @import("std");
const regex = @import("root.zig");
const unicode = @import("unicode.zig");

const testing = std.testing;
const gpa = testing.allocator;

/// The first match of `pattern` in `subject`, compared with `expected` (null
/// for no match).
fn check(options: regex.Options, pattern: []const u8, subject: []const u8, expected: ?[]const u8) !void {
    errdefer std.debug.print("pattern '{s}', subject '{s}'\n", .{ pattern, subject });
    var diag: regex.Diagnostic = .{};
    var re = regex.Regex.compile(gpa, pattern, options, &diag) catch |err| {
        std.debug.print("{s} at {d}\n", .{ diag.message, diag.pos });
        return err;
    };
    defer re.deinit(gpa);
    var s = try re.searcher(gpa);
    defer s.deinit();
    const found = try s.find(subject, 0);
    if (expected) |e| {
        const m = found orelse return error.TestExpectedMatch;
        try testing.expectEqualStrings(e, subject[m.start()..m.end()]);
    } else try testing.expect(found == null);
}

const bytes: regex.Options = .{ .dialect = .pcre, .pcre = .{ .dollar_endonly = true } };
const utf: regex.Options = .{ .dialect = .pcre, .utf8 = true, .pcre = .{ .dollar_endonly = true, .ascii_digits = true } };

fn repeated(c: u8, comptime n: usize) [n]u8 {
    return @splat(c);
}

const Case = struct { []const u8, []const u8, ?[]const u8 };

fn run(options: regex.Options, cases: []const Case) !void {
    for (cases) |c| try check(options, c[0], c[1], c[2]);
}

test "pcre: match reset, references and calls" {
    try run(bytes, &.{
        .{ "a\\Kb", "ab", "b" },
        .{ "(?P<x>a)(?P=x)", "aa", "aa" },
        .{ "(a)(b)\\g{-1}\\g{-2}", "abba", "abba" },
        .{ "(?<n>a)\\k<n>\\k{n}\\k'n'", "aaaa", "aaaa" },
        .{ "(a)\\g1\\g{1}", "aaa", "aaa" },
        .{ "\\((?:[^()]|(?R))*\\)", "x(a(b)c)y", "(a(b)c)" },
        .{ "^(\\((?:[^()]++|(?1))*\\))$", "(a(b))", "(a(b))" },
        .{ "^(?<pal>(?:(.)(?&pal)\\g{-1})|.?)$", "abba", "abba" },
        .{ "^(?<pal>(?:(.)(?&pal)\\g{-1})|.?)$", "ab", null },
        .{ "(?(DEFINE)(?<d>\\d\\d))(?&d):(?P>d)", "12:34", "12:34" },
        .{ "(a)(?1)\\g<1>\\g'1'", "aaaa", "aaaa" },
        .{ "(?+1)(a)(?-1)", "aaa", "aaa" },
        .{ "(?J)(?:(?<n>a)|(?<n>b))\\k<n>", "bb", "bb" },
        .{ "(?|(a)x|(b)y)\\1", "byb", "byb" },
    });
}

test "pcre: conditionals" {
    try run(bytes, &.{
        .{ "(\\d)(?(1)x|y)", "1x", "1x" },
        .{ "^(a)?(?(1)b|c)$", "c", "c" },
        .{ "^(?<q>\")?\\w+(?(<q>)\")$", "\"ab", null },
        .{ "(?(R)a|b(?R)?)", "ba", "ba" },
        .{ "((?(R1)x|y(?1)?))", "yx", "yx" },
        .{ "(?<r>(?(R&r)x|y(?&r)?))", "yx", "yx" },
        .{ "(?(?=a)ab|cd)", "cd", "cd" },
        .{ "(?(?!a)cd|ab)", "ab", "ab" },
        .{ "(?(?<=a)x|y)", "ax", "x" },
        .{ "(?(VERSION>=10.4)y|n)", "yn", "y" },
    });
}

test "pcre: backtracking verbs" {
    try run(bytes, &.{
        .{ "aaa(*SKIP)(*F)|a+", "aaaaaaaa", "aa" },
        .{ "a+(*PRUNE)ab", "aaab", null },
        .{ "a+(*COMMIT)ab", "aaab", null },
        .{ "(*COMMIT)abc", "xyzabc", "abc" },
        .{ "(*NO_START_OPT)(*COMMIT)abc", "xyzabc", null },
        .{ "(*COMMIT)b|ac", "xb", null },
        .{ "(?i)(*COMMIT)b", "cb", "b" },
        .{ "(*COMMIT)b|ba", "ab", "b" },
        .{ "(?i:a)|(*COMMIT)a", "ba", null },
        .{ "a(*ACCEPT)b", "ab", "a" },
        .{ "a(*ACCEPT)??b", "ab", "ab" },
        .{ "(a(*ACCEPT)b|c)d", "ad", "a" },
        .{ "x(*:m)y(*SKIP:m)z|y", "xyq", "y" },
        .{ "^(?:a(*THEN)b|ac)", "ac", "ac" },
        .{ "a+(*THEN)b", "aaac aab", "aab" },
        .{ "((?*(*THEN)(a))?)", "b", "" },
        .{ "b((?!(?*))|b)", "b", null },
        .{ "(?=a(*COMMIT)b)ab|ac", "ac", null },
        .{ "(?!a(*COMMIT)b)ac", "ac", "ac" },
        .{ "(*FAIL)|b", "b", "b" },
    });
}

test "pcre: assertions" {
    try run(bytes, &.{
        .{ "(?<=a{1,3})b", "aaab", "b" },
        .{ "(?<=a|bb)c", "bbc", "c" },
        .{ "(?<!a|bc)x", "ax bcx", null },
        .{ "(?<=(\\d{1,2}))x\\1$", "12x12", "x12" },
        .{ "(?<=(\\d{1,2}))x\\1$", "12x2", null },
        .{ "(?<=\\R)a", "x\r\na", "a" },
        .{ "(*pla:a)a(*nlb:b)", "a", "a" },
        .{ "(?*(\\w+))\\b.*?\\s\\1\\b", "ab cd ab", "ab cd ab" },
        .{ "(?<*aa|a)x", "aax", "x" },
        .{ "[[:<:]]ab[[:>:]]", "cab ab", "ab" },
        .{ "((?:a|b)+)(*scs:(1)ab)x", "abx", "abx" },
        .{ "((?:a|b)+)(*scs:(1)ab\\z)x", "bax", null },
        .{ "(?<k>\\d+)-(*scan_substring:(<k>)1)", "23- 123-", "123-" },
    });
}

test "pcre: escapes, classes, quantifiers and options" {
    try run(bytes, &.{
        .{ "\\o{101}\\x41\\101\\x{41}\\0101", "AAAA\x081", "AAAA\x081" },
        .{ "\\cI\\c[\\e", "\t\x1b\x1b", "\t\x1b\x1b" },
        .{ "\\N+", "ab\ncd", "ab" },
        .{ "\\V+", "ab\ncd", "ab" },
        .{ "a\\Rb", "a\r\nb", "a\r\nb" },
        .{ "[\\E^a]+", "a^x", "^x" },
        .{ "[\\Qa-z\\E]+", "-za b", "-za" },
        .{ "[]a]+", "a]b", "a]" },
        .{ "a{ 1 }b{,2}c{,}", "abbc{,}", "abbc{,}" },
        .{ "(?U)a+", "aaa", "a" },
        .{ "(?xx) [a b] + # comment", "ab c", "ab" },
        .{ "(?n)(a)(?<x>b)\\1", "abb", "abb" },
        .{ "(?i)a(?^)b", "Ab AB", "Ab" },
        .{ "\\Qa.b\\E+", "a.bbb", "a.bbb" },
        .{ "(?C)a(?C\"x\")b", "ab", "ab" },
    });
}

test "pcre: newline conventions and settings" {
    try run(bytes, &.{
        .{ "a$", "a\n", null },
        .{ "a\\Z", "a\n", "a" },
        .{ "(?m)^b$", "a\nb", "b" },
        .{ "(*CRLF)a$", "a\r", null },
        .{ "(*CR)(?m)a$", "a\rb", "a" },
        .{ "(*ANY).+", "ab\x85c", "ab" },
        .{ "(*NOTEMPTY)x*", "axx", "xx" },
        .{ "(*LIMIT_MATCH=100)a+b", "aab", "aab" },
    });
    try check(.{ .dialect = .pcre }, "a$", "a\n", "a");
}

test "pcre: -w and -x wrappers take part in recursion" {
    var word = bytes;
    word.pcre.whole = .word;
    try check(word, "a+", "baaa aa", "aa");
    try testing.expectError(error.InvalidPattern, regex.Regex.compile(gpa, "(*UCP)a", word, null));
    var line = bytes;
    line.pcre.whole = .line;
    try check(line, "\\((?R)?\\)", "(())", null);
    try check(line, "a|b", "b", "b");
}

test "pcre: errors" {
    for ([_][]const u8{
        "^*",             "\\b*",           "\\K*",           "{1}",       "a**",
        "a{1}{2}",        "[\\d-z]",        "[a-\\d]",        "\\u",       "[\\B]",
        "\\8",            "[[.a.]]",        "[[:foo:]]",      "[:alpha:]", "a{2,1}",
        "(?<=a+)b",       "(?<a>x)(?<a>y)", "(?<1a>x)",       "(?&nope)",  "(?(2)a)",
        "(?(DEFINE)a|b)", "(*FOO)",         "a(*UTF8)",       "\\x",       "(?z)",
        "[z-a]",          "a)",             "(",              "[",         "a\\",
        "\\g{0}",         "(?=\\K)",        "(?(1)a|b|c)(x)", "(*MARK)",   "(?i-x-s)",
        "(?<=\\X)a",      "\\N{U+41}",      "(?#x",           "[^]",       "\\y",
    }) |pattern| {
        errdefer std.debug.print("pattern '{s}'\n", .{pattern});
        try testing.expectError(error.InvalidPattern, regex.Regex.compile(gpa, pattern, bytes, null));
    }
    try testing.expectError(error.LimitExceeded, regex.Regex.compile(gpa, "a{65536}", bytes, null));
}

test "pcre: hostile patterns stay bounded" {
    for ([_][]const u8{ "(?R)a", "((?1))", "(a(?R)b|(?R))" }) |pattern| {
        var re = try regex.Regex.compile(gpa, pattern, bytes, null);
        defer re.deinit(gpa);
        var s = try re.searcher(gpa);
        defer s.deinit();
        if (s.find("aaaa", 0)) |_| return error.TestExpectedLimit else |_| {}
    }
    var options = bytes;
    options.limits.max_steps = 100_000;
    var re = try regex.Regex.compile(gpa, "(a+)+(*scs:(1)a+)b", options, null);
    defer re.deinit(gpa);
    var s = try re.searcher(gpa);
    defer s.deinit();
    try testing.expectError(error.StepLimitExceeded, s.find(&repeated('a', 40), 0));
    // Deep nesting is refused, not recursed into.
    try testing.expectError(error.LimitExceeded, regex.Regex.compile(gpa, &(repeated('(', 500) ++ repeated(')', 500)), bytes, null));
    try testing.expectError(error.LimitExceeded, regex.Regex.compile(gpa, "(?|" ++ &repeated('(', 500) ++ &repeated(')', 501), bytes, null));
}

test "pcre: UTF mode and Unicode properties" {
    if (!unicode.enabled) return;
    try run(utf, &.{
        .{ "\\w+", "é²_ ", "é²_" },
        .{ "\\d+", "1\u{663}", "1" },
        .{ "(?-aD)\\d+", "1\u{663}", "1\u{663}" },
        .{ "[[:digit:]]+", "1\u{663}", "1\u{663}" },
        .{ "(?aT)[[:digit:]]+", "1\u{663}", "1" },
        .{ "\\h+", "a\u{a0}\u{2003}b", "\u{a0}\u{2003}" },
        .{ "\\v+", "a\u{85}\u{2028}b", "\u{85}\u{2028}" },
        .{ "\\bé", ".é", "é" },
        .{ "(?aW)\\bé", "é", null },
        .{ "(?i)k+", "k\u{212a}", "k\u{212a}" },
        .{ "(?ri)k+", "k\u{212a}", "k" },
        .{ "(*TURKISH_CASING)(?i)i+", "i\u{130}I", "i\u{130}" },
        .{ "\\p{L&}+", "aBǅ1", "aBǅ" },
        .{ "\\p{Greek}+", "a αβ", "αβ" },
        .{ "\\p{Bidi_Class=AL}+", "a\u{627}", "\u{627}" },
        .{ "\\p{ExtPict}+", "a😀", "😀" },
        .{ "\\p{sc:Common}+", "a\u{640}1", "\u{640}1" },
        .{ "(?i)\\p{Lu}+", "1aB", "aB" },
        // Properties are not case-folded.
        .{ "(?i)\\p{Greek}+", "\u{b5}\u{3bc}", "\u{3bc}" },
        .{ "(?i)[[:upper:]]+", "aB", "B" },
        // U+0640 is Common, but used with Arabic and others only.
        .{ "\\p{Arabic}+", "a\u{640}", "\u{640}" },
        .{ "\\X", "e\u{301}x", "e\u{301}" },
        // Flags pair up, as documented (PCRE2 10.46 keeps them all together).
        .{ "\\X", "\u{1f1e6}\u{1f1e7}\u{1f1e8}", "\u{1f1e6}\u{1f1e7}" },
        .{ "\\X", "\u{1100}\u{1161}\u{11a8}a", "\u{1100}\u{1161}\u{11a8}" },
        .{ "(*sr:\\p{L}+)", "abαβ", "ab" },
        .{ "^(*sr:.+)$", "ひら漢字カタ", "ひら漢字カタ" },
        .{ "^(*asr:.+)$", "a\u{3b1}", null },
        .{ "(?<=é{1,2}|€)a", "€a", "a" },
        .{ "\\N{U+E9}\\x{e9}", "éé", "éé" },
        .{ "[^é]+", "éab", "ab" },
    });
    // Byte mode with UCP, and the settings a pattern can make itself.
    try run(bytes, &.{
        .{ "(*UCP)\\w+", "\xe9a", "\xe9a" },
        .{ "\\w+", "\xe9a", "a" },
        .{ "(*UTF)(*UCP)\\w+", "é", "é" },
    });
    try testing.expectError(error.InvalidPattern, regex.Regex.compile(gpa, "\\x{100}", bytes, null));
    try testing.expectError(error.InvalidPattern, regex.Regex.compile(gpa, "\\x{d800}", utf, null));
    try testing.expectError(error.InvalidPattern, regex.Regex.compile(gpa, "\\p{Letter}", utf, null));
}
