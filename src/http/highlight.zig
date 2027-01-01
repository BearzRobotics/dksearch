//! Colours a code block in a chat answer: comments, strings, numbers and keywords, as `<span class="hl-...">`.
//! It is a reader's aid, not a parser: a language it does not know is shown plain, and everything is escaped.

const std = @import("std");
const Writer = std.Io.Writer;

const Syntax = struct {
    names: []const []const u8,
    line: []const []const u8 = &.{},
    block: ?[2][]const u8 = null,
    quotes: []const u8 = "\"'",
    keywords: []const u8 = "",
    any_case: bool = false,
};

const syntaxes = [_]Syntax{
    .{ .names = &.{ "c", "h", "cpp", "c++", "java", "csharp", "cs", "go", "rust", "rs", "kotlin", "swift" }, .line = &.{"//"}, .block = .{ "/*", "*/" }, .keywords = "auto bool break case catch char class const continue default defer do double else enum extern false float fn for func goto if impl import include int interface let long match mod mut namespace new nil null package private protected pub public return short signed sizeof static struct switch template this throw true try type typedef union unsigned use using var virtual void volatile while" },
    .{ .names = &.{"zig"}, .line = &.{"//"}, .keywords = "align allowzero and anytype asm break callconv catch comptime const continue defer else enum errdefer error export extern false fn for if inline noalias null opaque or orelse packed pub resume return struct suspend switch test threadlocal true try undefined union unreachable usingnamespace var volatile while" },
    .{ .names = &.{ "js", "javascript", "ts", "typescript", "jsx", "tsx" }, .line = &.{"//"}, .block = .{ "/*", "*/" }, .quotes = "\"'`", .keywords = "async await break case catch class const continue debugger default delete do else enum export extends false finally for from function if implements import in instanceof interface let new null of return static super switch this throw true try type typeof undefined var void while yield" },
    .{ .names = &.{ "python", "py" }, .line = &.{"#"}, .keywords = "and as assert async await break class continue def del elif else except False finally for from global if import in is lambda None nonlocal not or pass raise return True try while with yield match case self" },
    .{ .names = &.{ "sh", "bash", "zsh", "shell", "console" }, .line = &.{"#"}, .keywords = "if then else elif fi for while until do done case esac in function return local export readonly set unset cd echo exit source sudo" },
    .{ .names = &.{"sql"}, .line = &.{"--"}, .block = .{ "/*", "*/" }, .any_case = true, .keywords = "add all alter and as asc begin between by case check column commit constraint create cross default delete desc distinct drop else end exists foreign from full group having in index inner insert into is join key left like limit not null on or order outer primary references right rollback select set table then union unique update values view when where with" },
    .{ .names = &.{ "toml", "yaml", "yml", "ini", "conf", "dockerfile", "makefile" }, .line = &.{ "#", ";" }, .keywords = "true false null yes no on off" },
    .{ .names = &.{ "json", "jsonc" }, .line = &.{"//"}, .quotes = "\"", .keywords = "true false null" },
    .{ .names = &.{ "html", "xml", "svg" }, .block = .{ "<!--", "-->" } },
    .{ .names = &.{ "css", "scss" }, .block = .{ "/*", "*/" } },
};

fn syntaxOf(lang: []const u8) ?*const Syntax {
    for (&syntaxes) |*s| for (s.names) |n| if (std.ascii.eqlIgnoreCase(n, lang)) return s;
    return null;
}

/// Whether `lang` names a language that is coloured.
pub fn known(lang: []const u8) bool {
    return syntaxOf(lang) != null;
}

fn escaped(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| try switch (c) {
        '&' => w.writeAll("&amp;"),
        '<' => w.writeAll("&lt;"),
        '>' => w.writeAll("&gt;"),
        '"' => w.writeAll("&quot;"),
        '\'' => w.writeAll("&#39;"),
        else => w.writeByte(c),
    };
}

fn span(w: *Writer, class: []const u8, s: []const u8) Writer.Error!void {
    try w.print("<span class=\"hl-{s}\">", .{class});
    try escaped(w, s);
    try w.writeAll("</span>");
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isKeyword(s: *const Syntax, word: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, s.keywords, ' ');
    while (it.next()) |k| if (if (s.any_case) std.ascii.eqlIgnoreCase(k, word) else std.mem.eql(u8, k, word)) return true;
    return false;
}

/// `code` escaped, coloured if `lang` is known.
pub fn write(w: *Writer, code: []const u8, lang: []const u8) Writer.Error!void {
    const s = syntaxOf(lang) orelse return escaped(w, code);
    var i: usize = 0;
    next: while (i < code.len) {
        const rest = code[i..];
        if (s.block) |b| if (std.mem.startsWith(u8, rest, b[0])) {
            const end = if (std.mem.indexOfPos(u8, rest, b[0].len, b[1])) |at| at + b[1].len else rest.len;
            try span(w, "c", rest[0..end]);
            i += end;
            continue;
        };
        // "#" and ";" start a comment only after a space or at the start of a line ("$#", "a;b").
        for (s.line) |mark| if (std.mem.startsWith(u8, rest, mark) and (mark.len > 1 or i == 0 or std.ascii.isWhitespace(code[i - 1]))) {
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            try span(w, "c", rest[0..end]);
            i += end;
            continue :next;
        };
        const c = rest[0];
        if (s.block != null or s.line.len > 0) if (std.mem.indexOfScalar(u8, s.quotes, c) != null) {
            // A string ends at its quote, or with its line if it has none (an apostrophe in prose).
            var end: usize = 1;
            while (end < rest.len and rest[end] != c and (rest[end] != '\n' or c == '`')) end += 1;
            if (end < rest.len and rest[end] == c) {
                // Step over an escaped quote.
                var slashes: usize = 0;
                while (end > slashes + 1 and rest[end - 1 - slashes] == '\\') slashes += 1;
                if (slashes % 2 == 1) {
                    end += 1;
                    while (end < rest.len and rest[end] != c and rest[end] != '\n') end += 1;
                }
                if (end < rest.len and rest[end] == c) {
                    try span(w, "s", rest[0 .. end + 1]);
                    i += end + 1;
                    continue;
                }
            }
        };
        if (isWord(c)) {
            var end: usize = 1;
            while (end < rest.len and isWord(rest[end])) end += 1;
            const word = rest[0..end];
            if (std.ascii.isDigit(c)) try span(w, "n", word) else if (isKeyword(s, word)) try span(w, "k", word) else try escaped(w, word);
            i += end;
            continue;
        }
        try escaped(w, rest[0..1]);
        i += 1;
    }
}

test "code is coloured by its language, and always escaped" {
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try write(&aw.writer, "const x = \"<a>\\\"b\"; // if <script>\nreturn 12;", "zig");
    const out = aw.written();
    for ([_][]const u8{ "<span class=\"hl-k\">const</span>", "<span class=\"hl-s\">&quot;&lt;a&gt;\\&quot;b&quot;</span>", "<span class=\"hl-c\">// if &lt;script&gt;</span>", "<span class=\"hl-n\">12</span>" }) |want| try std.testing.expect(std.mem.indexOf(u8, out, want) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<script") == null);
    aw.clearRetainingCapacity();
    try write(&aw.writer, "don't <b>", "unknown");
    try std.testing.expectEqualStrings("don&#39;t &lt;b&gt;", aw.written());
}
