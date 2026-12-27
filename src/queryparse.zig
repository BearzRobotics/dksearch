//! The query language of the search box, translated into an FTS5 MATCH
//! expression.
//!
//!     "kernel module"      exact phrase
//!     linux wayland        both words (AND is the default)
//!     linux AND wayland    both words, spelled out
//!     linux OR bsd         either word
//!     linux NOT android    linux, without android
//!     -android             the same, as a prefix on a word (needs a positive term)
//!     +linux               the word must be present (it is anyway; allowed for habit)
//!     (linux OR bsd) kernel   grouping
//!     comp*                words that start with "comp"
//!     compositor~          the word or one typo away from it (one edit)
//!     "window manager"~5   the words within five positions of each other
//!
//! `AND`, `OR` and `NOT` are operators only in capitals; in lower case they
//! are ordinary words, and any of them can be searched for literally by
//! quoting it. Everything the user types ends up inside a double-quoted FTS5
//! string, so column filters (`title:x`), `^`, `NEAR` and the other FTS5
//! operators cannot be written by hand: only the operators this module itself
//! emits reach SQLite. The parser is forgiving (a stray `)` is ignored, a
//! missing one is supplied, an unterminated quote runs to the end), and
//! bounded: 1024 bytes, 32 terms, nesting of 8, and a cap on what fuzzy
//! expansion may produce.

const std = @import("std");
const Allocator = std.mem.Allocator;
const search = @import("search.zig");
const snippets = @import("snippets.zig");
const lexicon = @import("lexicon.zig");
const wordforms = @import("wordforms.zig");

pub const max_query_bytes = 1024;
pub const max_terms = 32;
pub const max_depth = 8;
/// Fuzzy words must be this long (shorter ones have too many near neighbours).
pub const fuzzy_min_len = 3;
pub const fuzzy_max_len = 24;
/// Words shorter than this are never made fuzzy by `Options.fuzzy_words` (one
/// edit away from a three-letter word is most of the dictionary); writing
/// `word~` still works from `fuzzy_min_len`.
pub const implicit_fuzzy_min_len = 4;
/// Largest proximity distance accepted.
pub const max_near = 50;
/// Upper bound on the FTS5 expression, after fuzzy expansion.
const max_expression_bytes = 48 * 1024;

pub const Error = error{
    /// No positive, searchable term.
    EmptyQuery,
    /// Too long, too many terms, NUL byte, or the expansion grew too large.
    InvalidQuery,
    OutOfMemory,
};

pub const Options = struct {
    /// "Now" in Unix seconds, for relative dates such as `modified:7d`. Zero
    /// means unknown: relative dates are then not understood.
    now: i64 = 0,
    /// Treat every plain word as if it had been written `word~`: it also matches
    /// words one typo away. Applies to words only (not phrases, prefixes or
    /// words that are not plain letters and digits).
    fuzzy_words: bool = false,
    /// The query is for the long documents' chunks, whose table has no title column.
    chunks: bool = false,
    /// Stop words and synonyms (see `lexicon.zig`); null leaves the query as typed.
    lexicon: ?*const lexicon.Lexicon = null,
    /// Finds the words of the index that are within a number of edits of a word, for typo tolerance. Without it
    /// a fuzzy word is expanded to every spelling one edit away, whether or not it exists.
    expander: ?Expander = null,
    /// Leaves out of the required words those that are too common to be worth it (see `Common`); null keeps every word.
    common: ?Common = null,
    /// Also search each plain word as the other forms of it that the index has (see wordforms.zig); null: as typed.
    forms: ?Forms = null,
};

/// Looks words up in the index's vocabulary. `f` returns the words within `max_edits` of `word` (not `word`
/// itself), best first, at most `max_expansions`.
pub const Expander = struct {
    /// Whether the index has this word (lower case). A word it has is not respelled when the search is repeated with
    /// typo tolerance on its own account: only a word that is not there is.
    known: ?*const fn (ctx: *anyopaque, word: []const u8) bool = null,
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, arena: Allocator, word: []const u8, max_edits: u8) Allocator.Error![]const []const u8,
};

/// How many edits a fuzzy word may be off: one for words of three to five letters, two from six, unless the
/// person wrote `word~1` or `word~2`.
pub fn autoEdits(len: usize) u8 {
    return if (len < fuzzy_min_len) 0 else if (len <= 5) 1 else if (len <= 6) 2 else 3;
}

pub const max_expansions = 12;

/// What the output stage needs besides the words: the lexicon, and whether stop words are in force.
const Lx = struct {
    chunks: bool = false,
    lexicon: ?*const lexicon.Lexicon = null,
    stops: bool = false,
    expander: ?Expander = null,
    /// Words so common in the index that they are not worth requiring (see `Common`), when other words remain.
    common: ?Common = null,
    /// Where the words that were left out are noted (for telling the person), without repeats.
    ignored: ?*std.ArrayList([]const u8) = null,
    /// Where the words searched for in the text are noted (for making excerpts), without repeats.
    terms: ?*std.ArrayList(snippets.Term) = null,
    /// Where the index's own words that are other forms of a plain word are looked up ("program" finds "programming"), see
    /// wordforms.zig. Null: words are searched as typed.
    forms: ?Forms = null,
};

/// Question and filler words that are never worth requiring in a query that has other words ("how to program in c" is a
/// search for `program` and `c`): they say what kind of answer is wanted, not what it is about, and a page about the
/// thing rarely says "how". Quoted phrases, `title:` words and words someone excludes are not touched, and a query of
/// nothing else is searched as typed.
pub fn isFiller(word: []const u8) bool {
    const fillers = [_][]const u8{
        "how",    "what",  "why",  "when", "where", "which", "who", "is",   "are", "was", "were", "do", "does", "did", "can",  "could",
        "should", "would", "will", "i",    "me",    "my",    "you", "your", "to",  "in",  "on",   "at", "of",   "for", "with", "a",
        "an",     "the",
    };
    for (fillers) |f| if (std.ascii.eqlIgnoreCase(f, word)) return true;
    return false;
}

/// Decides whether a plain word is too common in the index to be required (it appears in a large share of the
/// documents): such a word is left out of the required terms of a query that has other words. The reason: ranking has
/// to read every occurrence of every required word, and a word like "in" has tens of thousands of long position
/// lists, which made searches such as "how to program in c" take many seconds for nothing a person wanted.
/// Looks up the words of the index that begin with `stem`, the commonest first (at most `limit`).
pub const Forms = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, arena: Allocator, stem: []const u8, limit: u32) Allocator.Error![]const []const u8,
};

pub const Common = struct {
    ctx: *anyopaque,
    isCommon: *const fn (ctx: *anyopaque, word: []const u8) bool,
};

pub const Parsed = struct {
    /// Conditions written in the query (`ext:pdf`, `size:>1mb`), to be applied
    /// to the documents. A query of filters alone has an empty `fts`.
    filters: []const search.Filter = &.{},
    /// True if `fuzzy_words` changed at least one word (so a repeat search
    /// with it can differ from the plain one).
    fuzzy_applied: bool = false,
    /// The FTS5 MATCH expression.
    fts: []const u8,
    /// The query as understood, for showing to the person who typed it.
    shown: []const u8,
    /// True if the query used anything beyond plain words and phrases.
    advanced: bool,
    /// Very common words that were left out of the required words (`Options.common`).
    ignored: []const []const u8 = &.{},
    /// Only very common words were typed, so they are searched after all.
    heavy: bool = false,
    /// For a heavy search of two or more plain words ("to be or not to be"): the words as one phrase, `"to be or not to be"`,
    /// which is selective where the words alone are not. Null otherwise.
    phrase: ?[]const u8 = null,
    /// The words the text is searched for (not those restricted to the title, nor excluded ones), lower case.
    terms: []const snippets.Term = &.{},
};

const Kind = enum { word, prefix, fuzzy, phrase, near };

/// Which full-text column a term is restricted to (`title:kernel`).
const Column = enum { title, body };

const Term = struct {
    text: []const u8,
    kind: Kind,
    /// Distance for `near`; for `fuzzy`, the edits asked for with `~1` or `~2` (0: by the word's length).
    n: u32 = 0,
    column: ?Column = null,
};

const Group = struct { node: *Or, column: ?Column = null };

const Unit = union(enum) {
    term: Term,
    group: Group,
};

const And = struct {
    positive: std.ArrayList(Unit) = .empty,
    negative: std.ArrayList(Unit) = .empty,
};

const Or = struct {
    branches: std.ArrayList(*And) = .empty,
};

const Lexer = struct {
    text: []const u8,
    i: usize = 0,
    /// A word that came glued to a column (`title:word`), handed out next.
    queued: ?[]const u8 = null,
    key_buf: [48]u8 = undefined,

    const Token = union(enum) {
        word: struct { text: []const u8, prefix: bool, fuzzy: bool, edits: u8 = 0 },
        phrase: struct { text: []const u8, near: ?u32 },
        /// `key:value`, with a key from `filter_keys`.
        filter: struct { key: []const u8, value: []const u8 },
        /// `title:` or `body:` (the restricted term follows).
        column: Column,
        lparen,
        rparen,
        op_and,
        op_or,
        op_not,
        plus,
        minus,
        end,
    };

    fn isSpace(b: u8) bool {
        return std.ascii.isWhitespace(b);
    }

    fn hasWordChar(s: []const u8) bool {
        for (s) |b| if (std.ascii.isAlphanumeric(b) or b >= 0x80) return true;
        return false;
    }

    fn next(self: *Lexer) Token {
        if (self.queued) |w| {
            self.queued = null;
            return finishWord(w);
        }
        while (self.i < self.text.len and isSpace(self.text[self.i])) self.i += 1;
        if (self.i >= self.text.len) return .end;
        const ch = self.text[self.i];
        switch (ch) {
            '(' => {
                self.i += 1;
                return .lparen;
            },
            ')' => {
                self.i += 1;
                return .rparen;
            },
            '+', '-' => {
                // A sign only when something follows it directly.
                if (self.i + 1 < self.text.len and !isSpace(self.text[self.i + 1])) {
                    self.i += 1;
                    return if (ch == '+') .plus else .minus;
                }
            },
            '"' => {
                const start = self.i + 1;
                const close = std.mem.indexOfScalarPos(u8, self.text, start, '"');
                const end = close orelse self.text.len;
                self.i = if (close) |c| c + 1 else self.text.len;
                var near: ?u32 = null;
                if (close != null and self.i < self.text.len and self.text[self.i] == '~') {
                    var j = self.i + 1;
                    var n: u32 = 0;
                    const digits_start = j;
                    while (j < self.text.len and std.ascii.isDigit(self.text[j]) and j - digits_start < 4) : (j += 1) n = n * 10 + (self.text[j] - '0');
                    if (j > digits_start) {
                        near = @min(n, max_near);
                        self.i = j;
                    }
                }
                return .{ .phrase = .{ .text = self.text[start..end], .near = near } };
            },
            else => {},
        }
        // A word runs to whitespace, a quote or a parenthesis.
        const start = self.i;
        var end = start;
        while (end < self.text.len and !isSpace(self.text[end]) and self.text[end] != '"' and self.text[end] != '(' and self.text[end] != ')') end += 1;
        self.i = end;
        const w = self.text[start..end];
        if (std.mem.eql(u8, w, "AND")) return .op_and;
        if (std.mem.eql(u8, w, "OR")) return .op_or;
        if (std.mem.eql(u8, w, "NOT")) return .op_not;
        // `key:value`: a filter, or a column restriction (`title:`/`body:`).
        if (std.mem.indexOfScalar(u8, w, ':')) |colon| if (colon > 0 and colon < self.key_buf.len) {
            const key = std.ascii.lowerString(self.key_buf[0..colon], w[0..colon]);
            var value = w[colon + 1 ..];
            if (columnOf(key)) |col| {
                if (value.len > 0) self.queued = value;
                return .{ .column = col };
            }
            if (isFilterKey(key)) {
                if (value.len == 0 and self.i < self.text.len and self.text[self.i] == '"') {
                    const open = self.i + 1;
                    const close = std.mem.indexOfScalarPos(u8, self.text, open, '"');
                    value = self.text[open .. close orelse self.text.len];
                    self.i = if (close) |c2| c2 + 1 else self.text.len;
                }
                if (value.len > 0) return .{ .filter = .{ .key = key, .value = value } };
            }
        };
        return finishWord(w);
    }

    /// A plain word with its `*` or `~` suffix taken off.
    fn finishWord(word: []const u8) Token {
        var w = word;
        var prefix = false;
        var fuzzy = false;
        var edits: u8 = 0;
        // `word~` (the number of edits follows the word's length), `word~1` or `word~2`; any other digits mean `~2`.
        if (std.mem.lastIndexOfScalar(u8, w, '~')) |t| {
            const tail = w[t + 1 ..];
            var all_digits = true;
            for (tail) |b| if (!std.ascii.isDigit(b)) {
                all_digits = false;
            };
            if (all_digits and t > 0) {
                fuzzy = true;
                edits = if (tail.len == 0) 0 else if (tail[0] == '1') 1 else 2;
                w = w[0..t];
            }
        }
        if (!fuzzy and w.len > 1 and w[w.len - 1] == '*') {
            prefix = true;
            w = w[0 .. w.len - 1];
        }
        return .{ .word = .{ .text = w, .prefix = prefix, .fuzzy = fuzzy, .edits = edits } };
    }
};

fn columnOf(key: []const u8) ?Column {
    if (std.mem.eql(u8, key, "title")) return .title;
    if (std.mem.eql(u8, key, "body") or std.mem.eql(u8, key, "text")) return .body;
    return null;
}

const filter_names = [_]struct { []const u8, search.FilterField }{
    .{ "collection", .collection },
    .{ "source", .source },
    .{ "src", .source },
    .{ "connector", .source },
    .{ "lang", .language },
    .{ "language", .language },
    .{ "mime", .mime },
    .{ "type", .kind },
    .{ "kind", .kind },
    .{ "ext", .ext },
    .{ "extension", .ext },
    .{ "domain", .domain },
    .{ "site", .domain },
    .{ "host", .domain },
    .{ "path", .path },
    .{ "dir", .path },
    .{ "author", .author },
    .{ "by", .author },
    .{ "size", .size },
    .{ "modified", .modified },
    .{ "updated", .modified },
    .{ "created", .created },
    .{ "published", .created },
    .{ "date", .created },
    .{ "indexed", .indexed },
    .{ "added", .indexed },
    .{ "tag", .tag },
};

fn isMetaKey(key: []const u8) bool {
    const prefix = if (std.mem.startsWith(u8, key, "meta.")) "meta." else if (std.mem.startsWith(u8, key, "field.")) "field." else return false;
    const name = key[prefix.len..];
    if (name.len == 0 or name.len > 32) return false;
    for (name) |b| if (!(std.ascii.isAlphanumeric(b) or b == '_' or b == '-' or b == '.')) return false;
    return true;
}

fn isFilterKey(key: []const u8) bool {
    for (filter_names) |f| if (std.mem.eql(u8, key, f[0])) return true;
    return isMetaKey(key);
}

const max_filter_text = 200;
const max_filters = 16;

fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The start and the last second of a date written `2026`, `2026-03` or `2026-03-15`.
fn datePeriod(text: []const u8) ?struct { start: i64, end: i64 } {
    var it = std.mem.splitScalar(u8, text, '-');
    const ys = it.next() orelse return null;
    if (ys.len != 4) return null;
    const y = std.fmt.parseInt(i64, ys, 10) catch return null;
    if (y < 1970 or y > 2200) return null;
    const ms = it.next();
    const ds = it.next();
    if (it.next() != null) return null;
    if (ms == null) return .{ .start = daysFromCivil(y, 1, 1) * 86400, .end = daysFromCivil(y + 1, 1, 1) * 86400 - 1 };
    if (ms.?.len != 2) return null;
    const m = std.fmt.parseInt(i64, ms.?, 10) catch return null;
    if (m < 1 or m > 12) return null;
    if (ds == null) {
        const ny = if (m == 12) y + 1 else y;
        const nm = if (m == 12) 1 else m + 1;
        return .{ .start = daysFromCivil(y, m, 1) * 86400, .end = daysFromCivil(ny, nm, 1) * 86400 - 1 };
    }
    if (ds.?.len != 2) return null;
    const d = std.fmt.parseInt(i64, ds.?, 10) catch return null;
    if (d < 1 or d > 31) return null;
    const start = daysFromCivil(y, m, d) * 86400;
    return .{ .start = start, .end = start + 86399 };
}

/// "1500", "10k", "1.5mb", "2gb" as a number of bytes.
fn parseSize(text: []const u8) ?i64 {
    var t = text;
    var mult: i64 = 1;
    const units = [_]struct { []const u8, i64 }{ .{ "kb", 1 << 10 }, .{ "mb", 1 << 20 }, .{ "gb", 1 << 30 }, .{ "k", 1 << 10 }, .{ "m", 1 << 20 }, .{ "g", 1 << 30 }, .{ "b", 1 } };
    for (units) |u| if (t.len > u[0].len and std.ascii.eqlIgnoreCase(t[t.len - u[0].len ..], u[0])) {
        mult = u[1];
        t = t[0 .. t.len - u[0].len];
        break;
    };
    if (t.len == 0) return null;
    const v = std.fmt.parseFloat(f64, t) catch return null;
    if (!(v >= 0) or v > 1e15) return null;
    // The unit can take a number past what an i64 holds ("size:10000000000gb"), and converting that would panic.
    const bytes = v * @as(f64, @floatFromInt(mult));
    if (bytes > 9e18) return null;
    return @intFromFloat(bytes);
}

const Range = struct { min: ?i64 = null, max: ?i64 = null };

/// A numeric condition: `>x`, `>=x`, `<x`, `<=x`, `a..b`, a single value (the
/// whole period for a date), or for dates a span back from now (`7d`, `3w`,
/// `6m`, `1y`).
fn parseRange(field: search.FilterField, value: []const u8, now: i64) ?Range {
    const is_date = field != .size;
    const Edge = struct { lo: i64, hi: i64 };
    const edge = struct {
        fn of(f: search.FilterField, v: []const u8) ?Edge {
            if (f == .size) {
                const n = parseSize(v) orelse return null;
                return .{ .lo = n, .hi = n };
            }
            const p = datePeriod(v) orelse return null;
            return .{ .lo = p.start, .hi = p.end };
        }
    }.of;
    if (std.mem.indexOf(u8, value, "..")) |dots| {
        const a = value[0..dots];
        const b = value[dots + 2 ..];
        var r: Range = .{};
        if (a.len > 0) r.min = (edge(field, a) orelse return null).lo;
        if (b.len > 0) r.max = (edge(field, b) orelse return null).hi;
        if (a.len == 0 and b.len == 0) return null;
        return r;
    }
    if (std.mem.startsWith(u8, value, ">=")) return .{ .min = (edge(field, value[2..]) orelse return null).lo };
    if (std.mem.startsWith(u8, value, "<=")) return .{ .max = (edge(field, value[2..]) orelse return null).hi };
    if (std.mem.startsWith(u8, value, ">")) {
        const e = edge(field, value[1..]) orelse return null;
        return .{ .min = e.hi + 1 };
    }
    if (std.mem.startsWith(u8, value, "<")) {
        const e = edge(field, value[1..]) orelse return null;
        return .{ .max = e.lo - 1 };
    }
    if (is_date) {
        // A span back from now: 7d, 3w, 6m, 1y.
        if (value.len >= 2 and now > 0) {
            const unit = value[value.len - 1];
            const per: ?i64 = switch (unit) {
                'd' => 86400,
                'w' => 7 * 86400,
                'm' => 30 * 86400,
                'y' => 365 * 86400,
                else => null,
            };
            if (per) |sec| if (std.fmt.parseInt(i64, value[0 .. value.len - 1], 10)) |n| {
                if (n >= 0 and n <= 100000) return .{ .min = now - n * sec };
            } else |_| {};
        }
    }
    const e = edge(field, value) orelse return null;
    return .{ .min = e.lo, .max = e.hi };
}

/// The filter a `key:value` token stands for, or null if the value makes no
/// sense for that key (the token is then searched as ordinary text).
fn makeFilter(arena: Allocator, key: []const u8, value_in: []const u8, now: i64) Allocator.Error!?search.Filter {
    const value = std.mem.trim(u8, value_in, " \t");
    if (value.len == 0 or value.len > max_filter_text) return null;
    if (std.mem.indexOfScalar(u8, value, 0) != null) return null;
    var field: ?search.FilterField = null;
    var meta_key: []const u8 = "";
    for (filter_names) |f| if (std.mem.eql(u8, key, f[0])) {
        field = f[1];
    };
    if (field == null and isMetaKey(key)) {
        field = .meta;
        meta_key = try std.ascii.allocLowerString(arena, key[(std.mem.indexOfScalar(u8, key, '.') orelse 0) + 1 ..]);
    }
    const f = field orelse return null;
    switch (f) {
        .size, .modified, .created, .indexed => {
            const r = parseRange(f, value, now) orelse return null;
            return .{ .field = f, .min = r.min, .max = r.max };
        },
        .ext => {
            // One extension, or a list of them (`ext:pdf,docx,odt`): any of them.
            var parts: usize = 0;
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |part_in| {
                var v = std.mem.trim(u8, part_in, " \t");
                if (v.len > 0 and v[0] == '.') v = v[1..];
                if (v.len == 0 or v.len > 8) return null;
                for (v) |b| if (!std.ascii.isAlphanumeric(b)) return null;
                parts += 1;
                if (parts > 16) return null;
            }
            var clean: std.ArrayList(u8) = .empty;
            var it2 = std.mem.splitScalar(u8, value, ',');
            while (it2.next()) |part_in| {
                var v = std.mem.trim(u8, part_in, " \t");
                if (v.len > 0 and v[0] == '.') v = v[1..];
                if (clean.items.len > 0) try clean.append(arena, ',');
                for (v) |b| try clean.append(arena, std.ascii.toLower(b));
            }
            return .{ .field = f, .text = clean.items };
        },
        .domain => {
            for (value) |b| if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '-')) return null;
            return .{ .field = f, .text = try std.ascii.allocLowerString(arena, value) };
        },
        .source, .language, .path, .author => return .{ .field = f, .text = try arena.dupe(u8, value) },
        .mime, .kind, .tag, .collection => return .{ .field = f, .text = try std.ascii.allocLowerString(arena, value) },
        .meta => return .{ .field = f, .key = meta_key, .text = try std.ascii.allocLowerString(arena, value) },
    }
}

/// A condition written on its own, as in the query language: `ext:pdf`, `-domain:example.org`,
/// `size:>1mb`. Null if it is not one (an unknown key, or a value that makes no sense).
pub fn parseFilterString(arena: Allocator, text: []const u8, now: i64) Allocator.Error!?search.Filter {
    var t = std.mem.trim(u8, text, " \t");
    var negate = false;
    if (t.len > 0 and t[0] == '-') {
        negate = true;
        t = t[1..];
    }
    const colon = std.mem.indexOfScalar(u8, t, ':') orelse return null;
    if (colon == 0 or colon > 48) return null;
    const key = try std.ascii.allocLowerString(arena, t[0..colon]);
    if (!isFilterKey(key)) return null;
    var value = t[colon + 1 ..];
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
    var f = (try makeFilter(arena, key, value, now)) orelse return null;
    f.negate = negate;
    return f;
}

const Parser = struct {
    arena: Allocator,
    lex: Lexer,
    peeked: ?Lexer.Token = null,
    terms: usize = 0,
    advanced: bool = false,
    too_many: bool = false,
    fuzzy_words: bool = false,
    fuzzy_applied: bool = false,
    now: i64 = 0,
    filters: std.ArrayList(search.Filter) = .empty,
    /// How each filter was written, for showing the query back ("-ext:pdf").
    filter_text: std.ArrayList([]const u8) = .empty,
    pending_column: ?Column = null,

    fn peek(self: *Parser) Lexer.Token {
        if (self.peeked == null) self.peeked = self.lex.next();
        return self.peeked.?;
    }
    fn take(self: *Parser) Lexer.Token {
        const t = self.peek();
        self.peeked = null;
        return t;
    }

    fn parseOr(self: *Parser, depth: u32) Allocator.Error!*Or {
        const or_node = try self.arena.create(Or);
        or_node.* = .{};
        while (true) {
            const and_node = try self.parseAnd(depth);
            try or_node.branches.append(self.arena, and_node);
            if (self.peek() == .op_or) {
                _ = self.take();
                self.advanced = true;
                continue;
            }
            break;
        }
        return or_node;
    }

    fn parseAnd(self: *Parser, depth: u32) Allocator.Error!*And {
        const node = try self.arena.create(And);
        node.* = .{};
        var negate_next = false;
        while (true) {
            const t = self.peek();
            switch (t) {
                .end, .op_or => break,
                .rparen => {
                    if (depth > 0) break;
                    _ = self.take(); // a stray ")" at the top level: ignored
                },
                .op_and => {
                    _ = self.take();
                    self.advanced = true;
                },
                .plus => {
                    _ = self.take();
                    self.advanced = true;
                },
                .minus, .op_not => {
                    _ = self.take();
                    self.advanced = true;
                    negate_next = true;
                },
                .column => |col| {
                    _ = self.take();
                    self.advanced = true;
                    self.pending_column = col;
                },
                .filter => |f| {
                    _ = self.take();
                    self.advanced = true;
                    const made = if (self.filters.items.len < max_filters) try makeFilter(self.arena, f.key, f.value, self.now) else null;
                    if (made) |flt| {
                        var fl = flt;
                        fl.negate = negate_next;
                        try self.filters.append(self.arena, fl);
                        try self.filter_text.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}{s}:{s}", .{ if (negate_next) "-" else "", f.key, f.value }));
                    } else if (self.terms < max_terms) {
                        // Not a condition that makes sense: search for it as text.
                        self.terms += 1;
                        const lit = try std.fmt.allocPrint(self.arena, "{s}:{s}", .{ f.key, f.value });
                        if (Lexer.hasWordChar(lit)) try (if (negate_next) node.negative else node.positive).append(self.arena, .{ .term = .{ .text = lit, .kind = .word } });
                    }
                    negate_next = false;
                },
                .lparen => {
                    _ = self.take();
                    if (depth + 1 >= max_depth) continue; // too deep: the parenthesis is ignored
                    // A column in front of a group restricts the whole group, not its first term.
                    const group_column = self.pending_column;
                    self.pending_column = null;
                    const inner = try self.parseOr(depth + 1);
                    if (self.peek() == .rparen) _ = self.take(); // a missing ")" is supplied
                    self.advanced = true;
                    const unit: Unit = .{ .group = .{ .node = inner, .column = group_column } };
                    try (if (negate_next) node.negative else node.positive).append(self.arena, unit);
                    negate_next = false;
                },
                .word => |w| {
                    _ = self.take();
                    if (!Lexer.hasWordChar(w.text) or std.mem.eql(u8, w.text, "\u{a7}") or std.mem.eql(u8, w.text, "\u{a7}\u{a7}")) continue;
                    if (self.terms >= max_terms) {
                        self.too_many = true;
                        continue;
                    }
                    self.terms += 1;
                    var kind: Kind = if (w.fuzzy) .fuzzy else if (w.prefix) .prefix else .word;
                    if (kind != .word) self.advanced = true;
                    if (kind == .word and self.fuzzy_words and w.text.len >= implicit_fuzzy_min_len and fuzzyEligible(w.text)) {
                        kind = .fuzzy; // asked for through the options, not by the person: not "advanced"
                        self.fuzzy_applied = true;
                    }
                    const unit: Unit = .{ .term = .{ .text = w.text, .kind = kind, .n = w.edits, .column = self.pending_column } };
                    self.pending_column = null;
                    try (if (negate_next) node.negative else node.positive).append(self.arena, unit);
                    negate_next = false;
                },
                .phrase => |p| {
                    _ = self.take();
                    if (!Lexer.hasWordChar(p.text)) continue;
                    if (self.terms >= max_terms) {
                        self.too_many = true;
                        continue;
                    }
                    self.terms += 1;
                    const kind: Kind = if (p.near != null) .near else .phrase;
                    if (kind == .near) self.advanced = true;
                    const unit: Unit = .{ .term = .{ .text = p.text, .kind = kind, .n = p.near orelse 0, .column = self.pending_column } };
                    self.pending_column = null;
                    try (if (negate_next) node.negative else node.positive).append(self.arena, unit);
                    negate_next = false;
                },
            }
        }
        return node;
    }
};

/// Whether a word can be fuzzy-expanded: plain letters and digits of a length
/// that has few enough neighbours to be useful.
pub fn fuzzyEligible(word: []const u8) bool {
    if (word.len < fuzzy_min_len or word.len > fuzzy_max_len) return false;
    for (word) |b| if (!std.ascii.isAlphanumeric(b)) return false;
    return true;
}

test "a canon is found however it is cited, and a bare c. is not one" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "canon 915", "can. 915", "cann. 915", "CIC can. 915", "c. 915 CIC", "CIC, c. 915", "can. 915 \u{a7}2 CIC/83", "CCEO c. 915" }) |text| {
        const r = (try referenceAt(a, text)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("\"can 915\" OR \"canon 915\"", r.names);
        try std.testing.expectEqual(text.len, r.len);
    }
    for ([_][]const u8{ "c. 915", "can 915 people vote", "canon law", "cic 1983", "canon 915th" }) |text|
        try std.testing.expect(try referenceAt(a, text) == null);
}

test "annotated editions, unpunctuated court rules and lists of sections are read" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "42 U.S.C.A. \u{a7} 1983", "42 U.S.C.S. \u{a7} 1983", "42 USCA 1983" }) |text|
        try std.testing.expectEqualStrings("\"42 u s c 1983\"", (try statuteAt(a, text)).?[0]);
    try std.testing.expect(std.mem.startsWith(u8, (try referenceAt(a, "Mich Ct R 2.116")).?.names, "\"mcr 2 116\""));
    for ([_][]const u8{ "18 USC \u{a7}\u{a7} 241-242", "18 U.S.C. \u{a7}\u{a7} 241, 242", "18 U.S.C. \u{a7}\u{a7} 241 and 242" }) |text| {
        const got = try quoteStatutes(a, text);
        try std.testing.expectEqualStrings("(\"18 u s c 241\" OR \"18 u s c 242\")", got);
    }
    // One section, and what follows it is left as words.
    try std.testing.expectEqualStrings("\"18 u s c 241\", 2 counts", try quoteStatutes(a, "18 U.S.C. \u{a7} 241, 2 counts"));
}

test "the Indigo Book's edition notes are not searched for" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "5 U.S.C.A. \u{a7} 572 (West 2021)", "5 U.S.C. \u{a7} 572 (LexisNexis current through July 22, 2021)", "5 U.S.C. \u{a7} 572 (2012 & Supp. I 2013)", "5 U.S.C. \u{a7} 572 (West)", "5 U.S.C. \u{a7} 572(a) (2021)" }) |text|
        try std.testing.expectEqualStrings("\"5 u s c 572\"", try quoteStatutes(a, text));
    try std.testing.expectEqualStrings("(\"21 u s c 301\" OR \"21 u s c 399i\")", try quoteStatutes(a, "21 U.S.C. \u{a7}\u{a7} 301-399i"));
    try std.testing.expectEqualStrings("(\"18 u s c 241\" OR \"18 u s c 242\" OR \"18 u s c 243\")", try quoteStatutes(a, "18 U.S.C. \u{a7}\u{a7} 241-243"));
    // Words in parentheses that are not such a note stay.
    try std.testing.expectEqualStrings("\"mcl 750 1\" (penalty)", try quoteStatutes(a, "MCL 750.1 (penalty)"));
}

test "Michigan's constitution and an Act cited with its codification" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "Const 1963, art 1, \u{a7} 14", "Mich. Const. art. I, \u{a7} 14", "Michigan Constitution article 1 section 14", "Mich Const art I sec 14" }) |text|
        try std.testing.expectEqualStrings("\"mcl article i 14\"", (try referenceAt(a, text)).?.names);
    try std.testing.expect(try referenceAt(a, "U.S. Const. art. I, \u{a7} 8") == null);
    try std.testing.expectEqualStrings("\"17 u s c 1201\"", try quoteStatutes(a, "Digital Millennium Copyright Act of 1998 \u{a7} 103, 17 U.S.C.A. \u{a7} 1201 (West)"));
    try std.testing.expect(std.mem.startsWith(u8, try quoteStatutes(a, "the Act \u{a7} 5, and more"), "the Act "));
}

test "federal regulations are found however they are cited" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "29 C.F.R. \u{a7} 1910.134", "29 CFR 1910.134", "29 C.F.R. 1910.134(c)(1) (2020)" }) |text|
        try std.testing.expectEqualStrings("\"29 c f r 1910 134\"", try quoteStatutes(a, text));
}

test "session laws are found by public law number or page" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "Pub. L. 104-191", "Pub. L. No. 104-191", "Public Law 104\u{2013}191", "P.L. 104-191" }) |text|
        try std.testing.expectEqualStrings("\"pub l 104 191\"", try quoteStatutes(a, text));
    try std.testing.expectEqualStrings("\"110 stat 1936\"", try quoteStatutes(a, "110 Stat. 1936"));
}

test "catechism, Denzinger, church orders and the old canonical collections are read" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{ .{ "CCC 2267", "\"ccc 2267\"" }, .{ "DH 3074", "\"dh 3074\"" }, .{ "BCO 24-1", "\"bco 24 1\"" }, .{ "WCF 25.2", "\"wcf 25 2\"" }, .{ "C. 23 q. 4", "\"c 23 q 4\"" }, .{ "X 1.2.3", "\"x 1 2 3\"" } }) |case| {
        const r = (try referenceAt(a, case[0])) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, r.names, case[1]) != null);
        try std.testing.expectEqual(case[0].len, r.len);
    }
    for ([_][]const u8{ "ds 3 games", "C. 23 Smith", "X 1.2", "catechism class" }) |text|
        try std.testing.expect(try referenceAt(a, text) == null);
}

fn labelAt(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "material", "tradition", "role" }) |name| {
        if (text.len > name.len and std.mem.startsWith(u8, text, name) and text[name.len] == ':') return name;
    }
    return null;
}

test "material: asks for a kind of writing" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("grace tag:material-council -tag:material-papal", try quoteStatutes(a, "grace material:council -material:papal"));
    try std.testing.expectEqualStrings("grace tag:tradition-catholic tag:role-primary", try quoteStatutes(a, "grace tradition:catholic role:primary"));
}

test "a rule with a letter is not the rule without it" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expect(std.mem.startsWith(u8, (try referenceAt(a, "MCR 5.743a")).?.names, "\"mcr 5 743a\""));
    try std.testing.expect(std.mem.startsWith(u8, (try referenceAt(a, "MCR 2.116(C) and")).?.names, "\"mcr 2 116\""));
}

test "a statute is found with an en dash, and the chunk query names no title column" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = (try statuteAt(a, "42 U.S.C. 2000e\u{2013}2")).?;
    try std.testing.expectEqualStrings("\"42 u s c 2000e-2\"", got[0]);
    const docs = try parseWith(a, "MCL 750.1", .{});
    try std.testing.expect(std.mem.indexOf(u8, docs.fts, "title :") != null);
    const chunks = try parseWith(a, "MCL 750.1", .{ .chunks = true });
    try std.testing.expect(std.mem.indexOf(u8, chunks.fts, "title :") == null);
}

/// Whether a phrase is one that `quoteStatutes` writes.
fn isStatutePhrase(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "mcl ") or std.mem.startsWith(u8, text, "mcr ") or std.mem.startsWith(u8, text, "pub l ") or std.mem.indexOf(u8, text, " stat ") != null or std.mem.indexOf(u8, text, " c f r ") != null or std.mem.indexOf(u8, text, " u s c ") != null;
}

/// A citation of a statute found at the start of `s`: the phrase that finds it, and how much of `s` it takes.
pub fn statuteAt(arena: Allocator, s: []const u8) Allocator.Error!?struct { []const u8, usize } {
    const Scan = struct {
        s: []const u8,
        i: usize = 0,

        fn lit(self: *@This(), word: []const u8) bool {
            if (!std.ascii.startsWithIgnoreCase(self.s[self.i..], word)) return false;
            self.i += word.len;
            return true;
        }
        fn spaces(self: *@This()) void {
            while (self.i < self.s.len and self.s[self.i] == ' ') self.i += 1;
        }
        fn run(self: *@This(), comptime ok: fn (u8) bool) []const u8 {
            const start = self.i;
            while (self.i < self.s.len and ok(self.s[self.i])) self.i += 1;
            return self.s[start..self.i];
        }
        /// The section sign or word, if written.
        fn sign(self: *@This()) void {
            self.spaces();
            for (section_words) |word| if (self.lit(word)) break;
            self.spaces();
        }
        /// `(a)(1)` after a section names a part of it: the whole section is what is found.
        fn parts(self: *@This()) void {
            while (self.i < self.s.len and self.s[self.i] == '(') {
                const close = std.mem.indexOfScalarPos(u8, self.s, self.i, ')') orelse return;
                if (close - self.i > 6) return;
                self.i = close + 1;
            }
        }
        fn number(c: u8) bool {
            return std.ascii.isDigit(c);
        }
        /// A section number, hyphens and en dashes included.
        fn sectionNumber(self: *@This()) []const u8 {
            const start = self.i;
            while (self.i < self.s.len) {
                if (std.ascii.isAlphanumeric(self.s[self.i]) or self.s[self.i] == '-') {
                    self.i += 1;
                } else if (std.mem.startsWith(u8, self.s[self.i..], "\u{2013}") and self.i + 3 < self.s.len and std.ascii.isAlphanumeric(self.s[self.i + 3])) {
                    self.i += 3;
                } else break;
            }
            return self.s[start..self.i];
        }
    };
    var c: Scan = .{ .s = s };
    // Michigan's statutes, as Michigan courts write them (MCL), as the Bluebook does (Mich. Comp. Laws) and spelled
    // out. Longer spellings come first.
    const mcl = [_][]const u8{ "Michigan Compiled Laws Annotated", "Michigan Compiled Laws", "Michigan Compiled Law", "Mich. Comp. Laws Ann.", "Mich. Comp. Laws Serv.", "Mich. Comp. Laws", "Mich Comp Laws", "M.C.L.A.", "M.C.L.", "MCLA ", "MCL " };
    const michigan = for (mcl) |word| {
        if (c.lit(word)) break true;
    } else false;
    if (michigan) {
        c.sign();
        const chapter = c.run(Scan.number);
        if (chapter.len == 0 or !c.lit(".")) return null;
        const sec = c.run(std.ascii.isAlphanumeric);
        if (sec.len == 0 or !std.ascii.isDigit(sec[0])) return null;
        c.parts();
        return .{ try std.fmt.allocPrint(arena, "\"mcl {s} {s}\"", .{ chapter, sec }), c.i };
    }
    // Session laws: `Pub. L. No. 104-191`, `Public Law 104\u{2013}191`.
    for ([_][]const u8{ "Public Law No. ", "Public Law ", "Pub. L. No. ", "Pub. L. ", "Pub.L. ", "P.L. " }) |word| {
        if (!c.lit(word)) continue;
        const congress = c.run(Scan.number);
        if (congress.len == 0 or !(c.lit("-") or c.lit("\u{2013}"))) return null;
        const number = c.run(Scan.number);
        if (number.len == 0) return null;
        return .{ try std.fmt.allocPrint(arena, "\"pub l {s} {s}\"", .{ congress, number }), c.i };
    }
    const title = c.run(Scan.number);
    if (title.len == 0) return null;
    c.spaces();
    // A page of the Statutes at Large: `110 Stat. 1936`.
    if (title.len <= 3 and c.lit("Stat. ")) {
        c.spaces();
        const page = c.run(Scan.number);
        if (page.len == 0) return null;
        return .{ try std.fmt.allocPrint(arena, "\"{s} stat {s}\"", .{ title, page }), c.i };
    }
    if (title.len > 2) return null;
    // Federal regulations: `29 C.F.R. § 1910.134`.
    if (c.lit("C.F.R.") or c.lit("CFR ")) {
        c.sign();
        const part = c.run(Scan.number);
        if (part.len == 0 or !c.lit(".")) return null;
        const sec = std.mem.trimEnd(u8, c.sectionNumber(), "-");
        if (sec.len == 0 or !std.ascii.isDigit(sec[0])) return null;
        c.parts();
        return .{ try std.fmt.allocPrint(arena, "\"{s} c f r {s} {s}\"", .{ title, part, sec }), c.i };
    }
    // The annotated editions print the same sections under the same numbers. Longer spellings come first.
    const codes = [_][]const u8{ "U.S. Code Annotated", "U.S. Code Service", "U.S. Code", "US Code", "U.S.C.A.", "U.S.C.S.", "U.S.C.", "U.S.C", "USCA ", "USCS ", "USC" };
    for (codes) |word| {
        if (c.lit(word)) break;
    } else return null;
    c.spaces();
    const appendix = c.lit("App.");
    c.sign();
    const written = std.mem.trimEnd(u8, c.sectionNumber(), "-");
    const sec = try std.mem.replaceOwned(u8, arena, written, "\u{2013}", "-");
    if (sec.len == 0 or !std.ascii.isDigit(sec[0])) return null;
    c.parts();
    return .{ try std.fmt.allocPrint(arena, "\"{s} u s c {s}{s}\"", .{ title, if (appendix) "app " else "", sec }), c.i };
}

/// How "section" is written. Longer spellings come first. Most keyboards have no section sign, and many by-laws and
/// constitutions write "Sec.", so they all mean the same thing.
const section_words = [_][]const u8{ "\u{a7}\u{a7}", "\u{a7}", "sections ", "section ", "secs. ", "secs ", "sec. ", "sec ", "sec." };

/// A numbered part of a document and the ways its name is written.
const Family = struct {
    written: []const []const u8,
    /// What to look for, each followed by the number.
    names: []const []const u8,
    /// Whether it has a sign (`\u{a7}`, `\u{b6}`) that the index drops: a document using the sign can then be found by
    /// the number alone.
    signed: bool = false,
    /// Whether its numbers may be Roman (`art. IV`).
    roman: bool = false,
};

const families = [_]Family{
    .{ .written = &section_words, .names = &.{ "sec ", "section " }, .signed = true },
    .{ .written = &.{ "\u{b6}\u{b6}", "\u{b6}", "paragraphs ", "paragraph ", "paras. ", "para. ", "para ", "par. " }, .names = &.{ "para ", "paragraph ", "par " }, .signed = true },
    .{ .written = &.{ "articles ", "article ", "arts. ", "art. " }, .names = &.{ "art ", "article " }, .roman = true },
    .{ .written = &.{ "clause ", "cl. " }, .names = &.{ "cl ", "clause " }, .roman = true },
};

pub const Reference = struct {
    /// The phrases for every spelling, joined by OR.
    names: []const u8,
    /// What else finds a document that writes the sign, to be joined on where a looser match is wanted.
    bare: ?[]const u8,
    /// How much of the text was read.
    len: usize,
};

/// A set of court rules: how its citations are written, and what to look for, each followed by the rule's number.
const Rules = struct { written: []const []const u8, names: []const []const u8 };

const rule_sets = [_]Rules{
    .{ .written = &.{ "Michigan Court Rules ", "Michigan Court Rule ", "Mich. Ct. R. ", "Mich Ct R ", "M.C.R. ", "MCR " }, .names = &.{ "mcr ", "michigan court rule " } },
    .{ .written = &.{ "Michigan Rules of Evidence ", "Michigan Rule of Evidence ", "Mich. R. Evid. ", "M.R.E. ", "MRE " }, .names = &.{ "mre ", "mich r evid " } },
    .{ .written = &.{ "Federal Rules of Civil Procedure ", "Federal Rule of Civil Procedure ", "Fed. R. Civ. P. ", "F.R.C.P. ", "FRCP " }, .names = &.{ "fed r civ p ", "frcp ", "federal rule of civil procedure " } },
    .{ .written = &.{ "Federal Rules of Criminal Procedure ", "Federal Rule of Criminal Procedure ", "Fed. R. Crim. P. ", "FRCrP " }, .names = &.{ "fed r crim p ", "frcrp ", "federal rule of criminal procedure " } },
    .{ .written = &.{ "Federal Rules of Appellate Procedure ", "Federal Rule of Appellate Procedure ", "Fed. R. App. P. ", "FRAP " }, .names = &.{ "fed r app p ", "frap ", "federal rule of appellate procedure " } },
    .{ .written = &.{ "Federal Rules of Evidence ", "Federal Rule of Evidence ", "Fed. R. Evid. ", "F.R.E. ", "FRE " }, .names = &.{ "fed r evid ", "fre ", "federal rule of evidence " } },
    .{ .written = &.{ "Federal Rules of Bankruptcy Procedure ", "Federal Rule of Bankruptcy Procedure ", "Fed. R. Bankr. P. ", "FRBP " }, .names = &.{ "fed r bankr p ", "frbp " } },
};

/// A court rule (`MCR 2.116(C)(10)`, `Fed. R. Civ. P. 12`) at the start of `s`.
fn ruleAt(arena: Allocator, s: []const u8) Allocator.Error!?Reference {
    for (rule_sets) |set| {
        var i: usize = for (set.written) |word| {
            if (std.ascii.startsWithIgnoreCase(s, word)) break word.len;
        } else continue;
        while (i < s.len and s[i] == ' ') i += 1;
        const start = i;
        while (i < s.len and (std.ascii.isDigit(s[i]) or (s[i] == '.' and i > start and i + 1 < s.len and std.ascii.isDigit(s[i + 1])))) i += 1;
        if (i == start) return null;
        // `5.743a` is a rule of its own, not a part of 5.743.
        if (i < s.len and std.ascii.isLower(s[i]) and (i + 1 >= s.len or !std.ascii.isAlphanumeric(s[i + 1]))) i += 1;
        const number = try arena.dupe(u8, s[start..i]);
        std.mem.replaceScalar(u8, number, '.', ' ');
        // A letter and the parts after it name a part of the rule: the whole rule is what is found.
        if (i < s.len and std.ascii.isUpper(s[i]) and (i + 1 >= s.len or !std.ascii.isAlphanumeric(s[i + 1]))) i += 1;
        while (i < s.len and s[i] == '(') {
            const close = std.mem.indexOfScalarPos(u8, s, i, ')') orelse break;
            if (close - i > 6) break;
            i = close + 1;
        }
        var names: std.ArrayList(u8) = .empty;
        for (set.names, 0..) |name, n| try names.print(arena, "{s}\"{s}{s}\"", .{ if (n > 0) " OR " else "", name, number });
        return .{ .names = names.items, .bare = null, .len = i };
    }
    return null;
}

/// The codes of canon law as they are named beside a canon: the Latin Church's of 1983 and 1917, and the Eastern
/// Churches'. Longer spellings come first.
const canon_codes = [_][]const u8{ "CIC/1983", "CIC/1917", "CIC/83", "CIC/17", "CIC 1983", "CIC 1917", "CCEO", "CIC" };

fn codeAt(s: []const u8) ?usize {
    for (canon_codes) |code| {
        if (!std.ascii.startsWithIgnoreCase(s, code)) continue;
        if (s.len > code.len and std.ascii.isAlphanumeric(s[code.len])) continue;
        return code.len;
    }
    return null;
}

/// A canon at the start of `s`: `canon 915`, `can. 1055 \u{a7}1`, `CIC can. 915`, `c. 915 CIC`, `CCEO c. 780`. A bare
/// `c.` is only a canon beside a code's name, being also `circa` and `chapter`. The code's name is taken with the
/// citation, so that a text which gives the canon without it is found.
fn canonAt(arena: Allocator, s: []const u8) Allocator.Error!?Reference {
    var i: usize = 0;
    var coded = false;
    if (codeAt(s)) |n| {
        i = n;
        while (i < s.len and (s[i] == ' ' or s[i] == ',')) i += 1;
        coded = true;
    }
    var short = false;
    for ([_][]const u8{ "canons ", "canon ", "cann. ", "can. ", "cc. ", "c. " }) |word| {
        if (!std.ascii.startsWithIgnoreCase(s[i..], word)) continue;
        short = word[1] == '.' or word[2] == '.';
        i += word.len;
        break;
    } else return null;
    while (i < s.len and s[i] == ' ') i += 1;
    const start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == start or i - start > 4 or (i < s.len and std.ascii.isAlphabetic(s[i]))) return null;
    const number = s[start..i];
    // A section of the canon names a part of it: the canon is what is found.
    var after = i;
    while (after < s.len and s[after] == ' ') after += 1;
    if (std.mem.startsWith(u8, s[after..], "\u{a7}")) {
        after += "\u{a7}".len;
        while (after < s.len and (s[after] == ' ' or std.ascii.isDigit(s[after]))) after += 1;
        while (after > i and s[after - 1] == ' ') after -= 1;
        i = after;
    }
    after = i;
    while (after < s.len and (s[after] == ' ' or s[after] == ',')) after += 1;
    if (after > i) if (codeAt(s[after..])) |n| {
        i = after + n;
        coded = true;
    };
    if (short and !coded) return null;
    return .{ .names = try std.fmt.allocPrint(arena, "\"can {s}\" OR \"canon {s}\"", .{ number, number }), .bare = null, .len = i };
}

/// A section of Michigan's constitution: `Const 1963, art 1, \u{a7} 14`, `Mich. Const. art. I, \u{a7} 14`, `Michigan
/// Constitution article 1 section 14`. Its sections are titled `MCL Article I \u{a7} 14`.
fn constitutionAt(arena: Allocator, s: []const u8) Allocator.Error!?Reference {
    var i: usize = for ([_][]const u8{ "Michigan Constitution of 1963", "Michigan Constitution", "Mich. Const.", "Mich Const", "Const. 1963", "Const 1963" }) |word| {
        if (std.ascii.startsWithIgnoreCase(s, word)) break word.len;
    } else return null;
    const skip = struct {
        fn over(text: []const u8, at: *usize, words: []const []const u8) bool {
            while (at.* < text.len and (text[at.*] == ' ' or text[at.*] == ',')) at.* += 1;
            for (words) |w| if (std.ascii.startsWithIgnoreCase(text[at.*..], w)) {
                at.* += w.len;
                while (at.* < text.len and text[at.*] == ' ') at.* += 1;
                return true;
            };
            return false;
        }
    };
    if (!skip.over(s, &i, &.{ "article ", "art. ", "art " })) return null;
    const roman = [_][]const u8{ "i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x", "xi", "xii" };
    const start = i;
    while (i < s.len and std.ascii.isAlphanumeric(s[i])) i += 1;
    const written = s[start..i];
    const article = for (roman, 1..) |r, n| {
        if (std.ascii.eqlIgnoreCase(written, r)) break r;
        if ((std.fmt.parseInt(usize, written, 10) catch 0) == n) break r;
    } else return null;
    if (!skip.over(s, &i, &.{ "section ", "sec. ", "sec ", "\u{a7}" })) return null;
    const from = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == from) return null;
    return .{ .names = try std.fmt.allocPrint(arena, "\"mcl article {s} {s}\"", .{ article, s[from..i] }), .bare = null, .len = i };
}

/// The other ways church texts are cited by number. Abbreviations are matched with their capitals, `ds` and `dh` being
/// words otherwise. The Catechism of the Catholic Church has 2865 paragraphs, so `CCC 1933` is read as one of them too.
fn churchAt(arena: Allocator, s: []const u8) Allocator.Error!?Reference {
    const Set = struct { written: []const []const u8, names: []const []const u8 };
    const sets = [_]Set{
        .{ .written = &.{ "CCC ", "Catechism of the Catholic Church ", "Catechism " }, .names = &.{ "ccc ", "catechism " } },
        .{ .written = &.{ "DS ", "DH ", "Denzinger " }, .names = &.{ "ds ", "dh ", "denzinger " } },
        .{ .written = &.{ "BCO ", "Book of Church Order " }, .names = &.{ "bco ", "book of church order " } },
        .{ .written = &.{ "WCF ", "Westminster Confession " }, .names = &.{ "wcf ", "westminster confession " } },
    };
    for (sets) |set| {
        var i: usize = for (set.written) |word| {
            if (std.mem.startsWith(u8, s, word)) break word.len;
        } else continue;
        const start = i;
        while (i < s.len and (std.ascii.isDigit(s[i]) or ((s[i] == '.' or s[i] == '-') and i > start and i + 1 < s.len and std.ascii.isDigit(s[i + 1])))) i += 1;
        if (i == start or (i < s.len and std.ascii.isAlphabetic(s[i]))) return null;
        const number = try arena.dupe(u8, s[start..i]);
        for (number) |*ch| if (ch.* == '.' or ch.* == '-') {
            ch.* = ' ';
        };
        var names: std.ArrayList(u8) = .empty;
        for (set.names, 0..) |name, n| try names.print(arena, "{s}\"{s}{s}\"", .{ if (n > 0) " OR " else "", name, number });
        return .{ .names = names.items, .bare = null, .len = i };
    }
    return decretalsAt(arena, s);
}

/// Gratian's Decretum (`C. 23 q. 4`) and the Decretals of Gregory IX (`X 1.2.3`).
fn decretalsAt(arena: Allocator, s: []const u8) Allocator.Error!?Reference {
    const read = struct {
        fn number(text: []const u8, at: *usize) ?[]const u8 {
            const start = at.*;
            while (at.* < text.len and std.ascii.isDigit(text[at.*])) at.* += 1;
            return if (at.* == start) null else text[start..at.*];
        }
    };
    var i: usize = 0;
    if (std.mem.startsWith(u8, s, "C. ")) {
        i = 3;
        const cause = read.number(s, &i) orelse return null;
        if (!std.ascii.startsWithIgnoreCase(s[i..], " q. ")) return null;
        i += 4;
        const question = read.number(s, &i) orelse return null;
        return .{ .names = try std.fmt.allocPrint(arena, "\"c {s} q {s}\"", .{ cause, question }), .bare = null, .len = i };
    }
    if (!std.mem.startsWith(u8, s, "X ")) return null;
    i = 2;
    var parts: [3][]const u8 = undefined;
    for (&parts, 0..) |*part, n| {
        if (n > 0) {
            if (i >= s.len or s[i] != '.') return null;
            i += 1;
        }
        part.* = read.number(s, &i) orelse return null;
    }
    return .{ .names = try std.fmt.allocPrint(arena, "\"x {s} {s} {s}\"", .{ parts[0], parts[1], parts[2] }), .bare = null, .len = i };
}

/// The amendments by their place: the word, the figure and the Roman numeral.
const amendments = [_][3][]const u8{
    .{ "first", "1st", "i" },                   .{ "second", "2nd", "ii" },               .{ "third", "3rd", "iii" },
    .{ "fourth", "4th", "iv" },                 .{ "fifth", "5th", "v" },                 .{ "sixth", "6th", "vi" },
    .{ "seventh", "7th", "vii" },               .{ "eighth", "8th", "viii" },             .{ "ninth", "9th", "ix" },
    .{ "tenth", "10th", "x" },                  .{ "eleventh", "11th", "xi" },            .{ "twelfth", "12th", "xii" },
    .{ "thirteenth", "13th", "xiii" },          .{ "fourteenth", "14th", "xiv" },         .{ "fifteenth", "15th", "xv" },
    .{ "sixteenth", "16th", "xvi" },            .{ "seventeenth", "17th", "xvii" },       .{ "eighteenth", "18th", "xviii" },
    .{ "nineteenth", "19th", "xix" },           .{ "twentieth", "20th", "xx" },           .{ "twenty-first", "21st", "xxi" },
    .{ "twenty-second", "22nd", "xxii" },       .{ "twenty-third", "23rd", "xxiii" },     .{ "twenty-fourth", "24th", "xxiv" },
    .{ "twenty-fifth", "25th", "xxv" },         .{ "twenty-sixth", "26th", "xxvi" },      .{ "twenty-seventh", "27th", "xxvii" },
};

/// An amendment of a constitution at the start of `s`, written `14th Amendment`, `Fourteenth Amendment` or
/// `amend. XIV`.
fn amendmentAt(arena: Allocator, s: []const u8) Allocator.Error!?Reference {
    var found: ?struct { usize, usize } = null;
    for ([_][]const u8{ "amendment ", "amend. ", "amdt. " }) |word| {
        if (!std.ascii.startsWithIgnoreCase(s, word)) continue;
        var end = word.len;
        while (end < s.len and std.ascii.isAlphanumeric(s[end])) end += 1;
        const written = s[word.len..end];
        for (amendments, 0..) |a, n| {
            var num: [2]u8 = undefined;
            const figure = std.fmt.bufPrint(&num, "{d}", .{n + 1}) catch unreachable;
            if (std.mem.eql(u8, written, figure) or std.ascii.eqlIgnoreCase(written, a[2])) found = .{ n, end };
        }
    }
    if (found == null) for (amendments, 0..) |a, n| for (a[0..2]) |ordinal| {
        if (!std.ascii.startsWithIgnoreCase(s, ordinal)) continue;
        const rest = s[ordinal.len..];
        if (!std.ascii.startsWithIgnoreCase(rest, " amendment")) continue;
        const end = ordinal.len + " amendment".len;
        if (end < s.len and std.ascii.isAlphanumeric(s[end])) continue;
        found = .{ n, end };
    };
    const n, const len = found orelse return null;
    const a = amendments[n];
    const word = try arena.dupe(u8, a[0]);
    std.mem.replaceScalar(u8, word, '-', ' ');
    return .{
        .names = try std.fmt.allocPrint(arena, "\"{s} amendment\" OR \"{s} amendment\" OR \"amendment {s}\" OR \"amend {s}\"", .{ word, a[1], a[2], a[2] }),
        .bare = null,
        .len = len,
    };
}

/// A numbered section, paragraph, article or clause named without a code (`\u{a7} 5`, `sec. 5`, `\u{b6} 3`, `Art. IV`)
/// at the start of `s`.
pub fn referenceAt(arena: Allocator, s: []const u8) Allocator.Error!?Reference {
    if (try ruleAt(arena, s)) |r| return r;
    if (try canonAt(arena, s)) |r| return r;
    if (try churchAt(arena, s)) |r| return r;
    if (try constitutionAt(arena, s)) |r| return r;
    if (try amendmentAt(arena, s)) |r| return r;
    for (families) |family| {
        var i: usize = for (family.written) |word| {
            if (std.ascii.startsWithIgnoreCase(s, word)) break word.len;
        } else continue;
        while (i < s.len and s[i] == ' ') i += 1;
        const start = i;
        if (i < s.len and std.ascii.isDigit(s[i])) {
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or ((s[i] == '.' or s[i] == '-') and i + 1 < s.len and std.ascii.isDigit(s[i + 1])))) i += 1;
        } else if (family.roman) {
            while (i < s.len and std.mem.indexOfScalar(u8, "IVXL", s[i]) != null) i += 1;
            if (i < s.len and std.ascii.isAlphanumeric(s[i])) return null;
        }
        if (i == start) return null;
        const number = try arena.dupe(u8, s[start..i]);
        for (number) |*ch| if (ch.* == '.' or ch.* == '-') {
            ch.* = ' ';
        };
        // `(a)(1)` names a part of the section: the whole section is what is found.
        while (i < s.len and s[i] == '(') {
            const close = std.mem.indexOfScalarPos(u8, s, i, ')') orelse break;
            if (close - i > 6) break;
            i = close + 1;
        }
        var names: std.ArrayList(u8) = .empty;
        for (family.names, 0..) |name, n| try names.print(arena, "{s}\"{s}{s}\"", .{ if (n > 0) " OR " else "", name, number });
        const bare: ?[]const u8 = if (!family.signed) null else if (std.mem.eql(u8, family.names[0], "sec "))
            try std.fmt.allocPrint(arena, "\"u s c {s}\" OR \"{s}\"", .{ number, number })
        else
            try std.fmt.allocPrint(arena, "\"{s}\"", .{number});
        return .{ .names = names.items, .bare = bare, .len = i };
    }
    return null;
}

/// The length of "v", "v.", "vs", "vs." or "versus" standing between two words at `i` of `text`, as in a case name.
fn versusAt(text: []const u8, i: usize) ?usize {
    if (i < 2) return null;
    for ([_][]const u8{ "versus ", "vs. ", "vs ", "v. ", "v " }) |word| {
        if (std.ascii.startsWithIgnoreCase(text[i..], word) and i + word.len < text.len) return word.len - 1;
    }
    return null;
}

/// `text` with the statute citations outside quotes turned into phrases: their numbers would else be left out as very
/// common words, and `§` is no word at all.
/// How much of `s` is the note a citation ends with, saying which edition was read: `(2021)`, `(West 2021)`,
/// `(LexisNexis current through July 22, 2021)`, `(2012 & Supp. I 2013)`, `(repealed 2015)`. It is no part of what is
/// looked for. 0 if `s` does not start with one.
fn editionNote(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    if (i >= s.len or s[i] != '(') return 0;
    const end = std.mem.indexOfScalarPos(u8, s, i, ')') orelse return 0;
    const inside = s[i + 1 .. end];
    if (inside.len > 80) return 0;
    for ([_][]const u8{ "West", "LexisNexis", "Lexis", "repealed ", "current through " }) |word| {
        if (std.ascii.startsWithIgnoreCase(inside, word)) return end + 1;
    }
    if (inside.len >= 4 and (std.mem.startsWith(u8, inside, "19") or std.mem.startsWith(u8, inside, "20")) and
        std.ascii.isDigit(inside[2]) and std.ascii.isDigit(inside[3]) and (inside.len == 4 or !std.ascii.isDigit(inside[4]))) return end + 1;
    return 0;
}

/// `"18 u s c 241-242"` after `\u{a7}\u{a7}` is its two ends. A hyphen may also be part of a section's number (`2000e-2`,
/// `1320a-7`): only two plain numbers, the second larger, are read as a range.
fn rangeEnds(arena: Allocator, phrase: []const u8) Allocator.Error![]const u8 {
    const inside = std.mem.trim(u8, phrase, "\"");
    const at = std.mem.lastIndexOfScalar(u8, inside, ' ') orelse return phrase;
    const number = inside[at + 1 ..];
    const dash = std.mem.indexOfScalar(u8, number, '-') orelse return phrase;
    const from = std.fmt.parseInt(u32, number[0..dash], 10) catch return phrase;
    // The last may have a letter: `301-399i`.
    const last = number[dash + 1 ..];
    const digits = if (last.len > 1 and std.ascii.isLower(last[last.len - 1])) last[0 .. last.len - 1] else last;
    const to = std.fmt.parseInt(u32, digits, 10) catch return phrase;
    if (to <= from) return phrase;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "\"{s} {d}\"", .{ inside[0..at], from });
    // A short range is every number in it; a long one, its ends.
    if (to - from <= 30) {
        var n = from + 1;
        while (n < to) : (n += 1) try out.print(arena, " OR \"{s} {d}\"", .{ inside[0..at], n });
    }
    try out.print(arena, " OR \"{s} {s}\"", .{ inside[0..at], last });
    return out.items;
}

/// The other sections of a list or range after `first`'s (`, 242`, `-242`, `and 243`): ` OR "..."` for each, and how
/// much of `s` they take. A range gives its two ends. Only for the U.S. Code, whose numbers follow the title.
fn moreSections(arena: Allocator, s: []const u8, first: []const u8) Allocator.Error!?struct { []const u8, usize } {
    const at = std.mem.lastIndexOfScalar(u8, first, ' ') orelse return null;
    if (std.mem.indexOf(u8, first, " u s c ") == null) return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var found: u32 = 0;
    while (found < 6) : (found += 1) {
        var j = i;
        for ([_][]const u8{ ", and ", ", ", " and ", " to ", "-", "\u{2013}" }) |between| {
            if (!std.mem.startsWith(u8, s[j..], between)) continue;
            j += between.len;
            break;
        } else break;
        const start = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        while (j > start and j < s.len and std.ascii.isLower(s[j])) j += 1;
        if (j == start or (j < s.len and std.ascii.isAlphanumeric(s[j]))) break;
        try out.print(arena, " OR {s} {s}\"", .{ first[0..at], s[start..j] });
        i = j;
    }
    return if (found == 0) null else .{ out.items, i };
}

/// The Indigo Book's parallel form, `Digital Millennium Copyright Act \u{a7} 103, 17 U.S.C. \u{a7} 1201`: the Act's name
/// and its own section number are not in the codified section, so only the codified citation is looked for.
fn afterActName(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const act = std.mem.indexOf(u8, text, " Act ") orelse return text;
    if (text.len == 0 or !std.ascii.isUpper(text[0])) return text;
    const sign = std.mem.indexOfPos(u8, text, act, "\u{a7} ") orelse return text;
    // Only `Act \u{a7}` or `Act of 1998 \u{a7}`.
    const between = text[act + " Act ".len .. sign];
    if (between.len != 0 and !(between.len == 8 and std.mem.startsWith(u8, between, "of "))) return text;
    const comma = std.mem.indexOfPos(u8, text, sign, ", ") orelse return text;
    if (comma - sign > 16) return text;
    const rest = text[comma + 2 ..];
    return if (try statuteAt(arena, rest) != null) rest else text;
}

fn quoteStatutes(arena: Allocator, whole: []const u8) Allocator.Error![]const u8 {
    const text = try afterActName(arena, whole);
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var i: usize = 0;
    var in_quotes = false;
    while (i < text.len) : (i += 1) {
        if (text[i] == '"') in_quotes = !in_quotes;
        if (in_quotes or (i > 0 and text[i - 1] != ' ' and !(text[i - 1] == '-' and labelAt(text[i..]) != null))) continue;
        var len: usize = 0;
        // `material:council` is the tag that says so, and `tradition:` and `role:` likewise.
        if (labelAt(text[i..])) |label| {
            try out.appendSlice(arena, text[copied..i]);
            try out.appendSlice(arena, "tag:");
            try out.appendSlice(arena, label);
            try out.append(arena, '-');
            copied = i + label.len + 1;
            i = copied - 1;
            continue;
        }
        if (try statuteAt(arena, text[i..])) |f| {
            try out.appendSlice(arena, text[copied..i]);
            len = f[1];
            // After `\u{a7}\u{a7}`, several sections: any of them is wanted.
            const several = std.mem.indexOf(u8, text[i..][0..f[1]], "\u{a7}\u{a7}") != null;
            const first = if (several) try rangeEnds(arena, f[0]) else f[0];
            const more = if (several) try moreSections(arena, text[i + f[1] ..], f[0]) else null;
            if (more != null or first.len != f[0].len) {
                try out.print(arena, "({s}{s})", .{ first, if (more) |m| m[0] else "" });
                if (more) |m| len += m[1];
            } else try out.appendSlice(arena, f[0]);
            len += editionNote(text[i + len ..]);
        } else if (try referenceAt(arena, text[i..])) |r| {
            try out.appendSlice(arena, text[copied..i]);
            try out.print(arena, "({s}", .{r.names});
            if (r.bare) |bare| try out.print(arena, " OR {s}", .{bare});
            try out.append(arena, ')');
            len = r.len;
        } else if (versusAt(text, i)) |n| {
            try out.appendSlice(arena, text[copied..i]);
            try out.appendSlice(arena, "(\"v\" OR \"vs\" OR \"versus\")");
            len = n;
        } else continue;
        copied = i + len;
        i = copied - 1;
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// Parses `text`. The result's strings are allocated from `arena`.
pub fn parse(arena: Allocator, text: []const u8) Error!Parsed {
    return parseWith(arena, text, .{});
}

pub fn parseWith(arena: Allocator, text: []const u8, options: Options) Error!Parsed {
    if (text.len > max_query_bytes) return error.InvalidQuery;
    // A NUL would end the string early inside SQLite's C code.
    if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidQuery;
    var p: Parser = .{ .arena = arena, .lex = .{ .text = try quoteStatutes(arena, text) }, .fuzzy_words = options.fuzzy_words, .now = options.now };
    const root = try p.parseOr(0);
    if (p.too_many) return error.InvalidQuery;

    var fts: std.ArrayList(u8) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    var terms: std.ArrayList(snippets.Term) = .empty;
    var lx: Lx = .{ .chunks = options.chunks, .lexicon = options.lexicon, .stops = options.lexicon != null and options.lexicon.?.stops.count() > 0, .expander = options.expander, .common = options.common, .ignored = &ignored, .terms = &terms, .forms = options.forms };
    var has_terms = try emitOr(arena, &fts, lx, root);
    var heavy = false;
    if (!has_terms and (lx.stops or lx.common != null)) {
        heavy = lx.common != null and ignored.items.len > 0;
        // Only stop words, or only very common words, were typed (`the`): search for them after all rather than for
        // nothing.
        lx.stops = false;
        lx.common = null;
        ignored.clearRetainingCapacity();
        terms.clearRetainingCapacity();
        fts.items.len = 0;
        has_terms = try emitOr(arena, &fts, lx, root);
    }
    if (!has_terms) {
        // Nothing to look for in the text. Conditions alone are a valid search
        // (everything that satisfies them), but only if at least one is positive.
        var positive = false;
        for (p.filters.items) |f| if (!f.negate) {
            positive = true;
        };
        if (!positive) return error.EmptyQuery;
        fts.items.len = 0;
    }
    if (fts.items.len > max_expression_bytes) return error.InvalidQuery;
    var shown: std.ArrayList(u8) = .empty;
    _ = try showOr(arena, &shown, root);
    for (p.filter_text.items) |t| {
        if (shown.items.len > 0) try shown.append(arena, ' ');
        try shown.appendSlice(arena, t);
    }
    var phrase: ?[]const u8 = null;
    if (heavy and !p.advanced and std.mem.indexOfScalar(u8, shown.items, ' ') != null) plain: {
        for (shown.items) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == ' ' or ch == '\'')) break :plain;
        phrase = try std.fmt.allocPrint(arena, "\"{s}\"", .{try std.ascii.allocLowerString(arena, shown.items)});
    }
    return .{ .phrase = phrase, .fts = fts.items, .shown = shown.items, .advanced = p.advanced, .fuzzy_applied = p.fuzzy_applied, .filters = p.filters.items, .ignored = ignored.items, .heavy = heavy, .terms = terms.items };
}

// ------------------------------------------------------------- FTS5 output

fn quoted(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(arena, '"');
    for (s) |b| {
        if (b == '"') try out.append(arena, '"'); // escape by doubling
        try out.append(arena, b);
    }
    try out.append(arena, '"');
}

/// Whether a plain word is left out of the required words (a question or filler word, or one so common in the index that
/// it does not help), noting it for the page to say so. Words with a column, and words someone asked to be respelled
/// (`word~2`), are never left out.
fn leftOut(arena: Allocator, lx: Lx, t: Term) Allocator.Error!bool {
    const c = lx.common orelse return false;
    if (t.column != null) return false;
    if (!(isFiller(t.text) or c.isCommon(c.ctx, t.text))) return false;
    if (lx.ignored) |list| {
        var seen = false;
        for (list.items) |w| if (std.ascii.eqlIgnoreCase(w, t.text)) {
            seen = true;
        };
        if (!seen) try list.append(arena, t.text);
    }
    return true;
}

/// Emits one term; false if it ends up with nothing to search for.
fn emitTerm(arena: Allocator, out: *std.ArrayList(u8), lx: Lx, t: Term) Allocator.Error!bool {
    switch (t.kind) {
        .word => {
            if (lx.stops and (lx.lexicon.?).isStop(t.text)) return false;
            if (try leftOut(arena, lx, t)) return false;
            const syn: []const []const u8 = if (lx.lexicon) |l| l.synonymsOf(t.text) else &.{};
            var stem_buf: [wordforms.max_word]u8 = undefined;
            if (lx.forms) |fl| if (t.column == null) if (wordforms.stemPrefix(&stem_buf, t.text)) |st| {
                // The word, and the other forms of it that the index has ("program" finds "programming"), each as its own
                // word so that each counts by how rare it is.
                const typed = try std.ascii.allocLowerString(arena, t.text);
                var picked: std.ArrayList([]const u8) = .empty;
                try picked.append(arena, typed);
                const found = try fl.f(fl.ctx, arena, st, wordforms.max_forms * 6);
                for (found) |w| {
                    if (picked.items.len >= wordforms.max_forms) break;
                    if (std.mem.eql(u8, w, typed) or !wordforms.isForm(st, w)) continue;
                    try picked.append(arena, w);
                }
                if (picked.items.len > 1 or syn.len > 0) {
                    try out.append(arena, '(');
                    for (picked.items, 0..) |w, i| {
                        if (i > 0) try out.appendSlice(arena, " OR ");
                        try quoted(arena, out, w);
                    }
                    for (syn) |sw| {
                        try out.appendSlice(arena, " OR ");
                        try quoted(arena, out, sw);
                    }
                    try out.append(arena, ')');
                    for (picked.items) |w| {
                        var wt = t;
                        wt.text = w;
                        try noteTerms(arena, lx, wt);
                    }
                    return true;
                }
            };
            if (syn.len == 0) {
                try quoted(arena, out, t.text);
            } else {
                try out.append(arena, '(');
                try quoted(arena, out, t.text);
                for (syn) |sw| {
                    try out.appendSlice(arena, " OR ");
                    try quoted(arena, out, sw);
                }
                try out.append(arena, ')');
            }
        },
        .phrase => if (t.column == null and !lx.chunks and isStatutePhrase(t.text)) {
            // The section itself has a title that begins with the citation: that counts on top of the mentions of it.
            try out.append(arena, '(');
            try quoted(arena, out, t.text);
            try out.appendSlice(arena, " OR title : ^");
            try quoted(arena, out, t.text);
            try out.append(arena, ')');
        } else try quoted(arena, out, t.text),
        .prefix => {
            try quoted(arena, out, t.text);
            try out.append(arena, '*');
        },
        .fuzzy => {
            if (lx.stops and (lx.lexicon.?).isStop(t.text)) return false;
            // A word that was only made fuzzy by the repeat of a search that found nothing is left out like any other.
            if (t.n == 0 and try leftOut(arena, lx, t)) return false;
            try emitFuzzy(arena, out, lx, t.text, @intCast(t.n));
        },
        .near => {
            // Split into words; one word is just that word.
            var words: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, t.text, " \t\r\n");
            while (it.next()) |w| if (Lexer.hasWordChar(w)) try words.append(arena, w);
            if (words.items.len == 0) return false;
            if (words.items.len == 1) {
                try quoted(arena, out, words.items[0]);
            } else {
                try out.appendSlice(arena, "NEAR(");
                for (words.items, 0..) |w, i| {
                    if (i > 0) try out.append(arena, ' ');
                    try quoted(arena, out, w);
                }
                try out.print(arena, ", {d})", .{t.n});
            }
        },
    }
    try noteTerms(arena, lx, t);
    return true;
}

/// Notes the words of an emitted term that the text is searched for, for making excerpts.
fn noteTerms(arena: Allocator, lx: Lx, t: Term) Allocator.Error!void {
    const list = lx.terms orelse return;
    if (t.column) |c| if (c == .title) return; // the excerpt is of the text
    var i: usize = 0;
    while (i < t.text.len) {
        while (i < t.text.len and !(std.ascii.isAlphanumeric(t.text[i]) or t.text[i] >= 0x80)) i += 1;
        const start = i;
        while (i < t.text.len and (std.ascii.isAlphanumeric(t.text[i]) or t.text[i] >= 0x80)) i += 1;
        if (i == start) break;
        const word = try std.ascii.allocLowerString(arena, t.text[start..i]);
        const prefix = t.kind == .prefix and i == t.text.len;
        var seen = false;
        for (list.items) |x| if (std.mem.eql(u8, x.text, word) and x.prefix == prefix) {
            seen = true;
        };
        if (!seen and list.items.len < 16) try list.append(arena, .{ .text = word, .prefix = prefix });
    }
}

const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";

/// `word` and every word one edit away (a letter dropped, swapped with its
/// neighbour, replaced or inserted), as an OR. Words that are not plain
/// letters and digits, or are too short or long, are searched as written.
fn emitFuzzy(arena: Allocator, out: *std.ArrayList(u8), lx: Lx, word: []const u8, asked_edits: u8) Allocator.Error!void {
    var plain = word.len >= fuzzy_min_len and word.len <= fuzzy_max_len;
    if (plain) for (word) |b| if (!std.ascii.isAlphanumeric(b)) {
        plain = false;
    };
    if (!plain) return quoted(arena, out, word);

    const lower = try std.ascii.allocLowerString(arena, word);
    // With the index's vocabulary: the words that exist within the allowed number of edits, best first.
    if (lx.expander) |ex| {
        if (asked_edits == 0) if (ex.known) |is_known| if (is_known(ex.ctx, lower)) return quoted(arena, out, lower);
        const edits = if (asked_edits > 0) asked_edits else autoEdits(lower.len);
        const found = try ex.f(ex.ctx, arena, lower, edits);
        try out.append(arena, '(');
        try quoted(arena, out, lower);
        for (found[0..@min(found.len, max_expansions)]) |w| {
            if (std.mem.eql(u8, w, lower)) continue;
            try out.appendSlice(arena, " OR ");
            try quoted(arena, out, w);
        }
        try out.append(arena, ')');
        return;
    }
    // Without a vocabulary every spelling one edit away is generated, which is only sensible for shorter words.
    if (lower.len > 12) return quoted(arena, out, lower);
    try out.append(arena, '(');
    try quoted(arena, out, lower);
    var buf: [fuzzy_max_len + 1]u8 = undefined;
    // Deletions.
    for (0..lower.len) |i| {
        @memcpy(buf[0..i], lower[0..i]);
        @memcpy(buf[i .. lower.len - 1], lower[i + 1 ..]);
        try out.appendSlice(arena, " OR ");
        try quoted(arena, out, buf[0 .. lower.len - 1]);
    }
    // Swaps of neighbours.
    for (0..lower.len - 1) |i| {
        if (lower[i] == lower[i + 1]) continue;
        @memcpy(buf[0..lower.len], lower);
        buf[i] = lower[i + 1];
        buf[i + 1] = lower[i];
        try out.appendSlice(arena, " OR ");
        try quoted(arena, out, buf[0..lower.len]);
    }
    // Substitutions.
    for (0..lower.len) |i| for (alphabet) |c| {
        if (c == lower[i]) continue;
        @memcpy(buf[0..lower.len], lower);
        buf[i] = c;
        try out.appendSlice(arena, " OR ");
        try quoted(arena, out, buf[0..lower.len]);
    };
    // Insertions.
    for (0..lower.len + 1) |i| for (alphabet) |c| {
        @memcpy(buf[0..i], lower[0..i]);
        buf[i] = c;
        @memcpy(buf[i + 1 .. lower.len + 1], lower[i..]);
        try out.appendSlice(arena, " OR ");
        try quoted(arena, out, buf[0 .. lower.len + 1]);
    };
    try out.append(arena, ')');
}

fn columnPrefix(arena: Allocator, out: *std.ArrayList(u8), col: ?Column) Allocator.Error!void {
    if (col) |c| try out.appendSlice(arena, switch (c) {
        .title => "title : ",
        .body => "body : ",
    });
}

fn emitUnit(arena: Allocator, out: *std.ArrayList(u8), lx: Lx, u: Unit) Allocator.Error!bool {
    switch (u) {
        .term => |t| {
            const mark = out.items.len;
            try columnPrefix(arena, out, t.column);
            if (!try emitTerm(arena, out, lx, t)) {
                out.items.len = mark;
                return false;
            }
            return true;
        },
        .group => |g| {
            const mark = out.items.len;
            try columnPrefix(arena, out, g.column);
            try out.append(arena, '(');
            if (!try emitOr(arena, out, lx, g.node)) {
                out.items.len = mark;
                return false;
            }
            try out.append(arena, ')');
            return true;
        },
    }
}

/// `(p1 AND p2) NOT (n1 OR n2)`; false if there is no positive part.
fn emitAnd(arena: Allocator, out: *std.ArrayList(u8), lx: Lx, a: *const And) Allocator.Error!bool {
    const mark = out.items.len;
    var wrote: usize = 0;
    // What is excluded is taken as typed: a very common word someone asks to leave out stays a word to leave out.
    var negative_lx = lx;
    negative_lx.common = null;
    negative_lx.forms = null; // a word to leave out is left out as typed
    negative_lx.terms = null; // and is not a word to look for in an excerpt
    if (a.negative.items.len > 0) try out.append(arena, '(');
    for (a.positive.items) |u| {
        const at = out.items.len;
        if (wrote > 0) try out.appendSlice(arena, " AND ");
        if (try emitUnit(arena, out, lx, u)) {
            wrote += 1;
        } else out.items.len = at;
    }
    if (wrote == 0) {
        out.items.len = mark;
        return false;
    }
    if (a.negative.items.len > 0) {
        try out.appendSlice(arena, ") NOT (");
        var neg: usize = 0;
        for (a.negative.items) |u| {
            const at = out.items.len;
            if (neg > 0) try out.appendSlice(arena, " OR ");
            if (try emitUnit(arena, out, negative_lx, u)) {
                neg += 1;
            } else out.items.len = at;
        }
        if (neg == 0) {
            // Nothing searchable to exclude: just the positive part.
            out.items.len = mark;
            try out.append(arena, '(');
            wrote = 0;
            for (a.positive.items) |u| {
                const at = out.items.len;
                if (wrote > 0) try out.appendSlice(arena, " AND ");
                if (try emitUnit(arena, out, lx, u)) wrote += 1 else out.items.len = at;
            }
        }
        try out.append(arena, ')');
    }
    return true;
}

fn emitOr(arena: Allocator, out: *std.ArrayList(u8), lx: Lx, o: *const Or) Allocator.Error!bool {
    var wrote: usize = 0;
    for (o.branches.items) |b| {
        const at = out.items.len;
        if (wrote > 0) try out.appendSlice(arena, " OR ");
        if (try emitAnd(arena, out, lx, b)) {
            wrote += 1;
        } else out.items.len = at;
    }
    return wrote > 0;
}

// ---------------------------------------------------------- readable output

fn showTerm(arena: Allocator, out: *std.ArrayList(u8), t: Term) Allocator.Error!void {
    switch (t.kind) {
        .word => try out.appendSlice(arena, t.text),
        .prefix => try out.print(arena, "{s}*", .{t.text}),
        .fuzzy => if (t.n > 0) try out.print(arena, "{s}~{d}", .{ t.text, t.n }) else try out.print(arena, "{s}~", .{t.text}),
        .phrase => try out.print(arena, "\"{s}\"", .{t.text}),
        .near => try out.print(arena, "\"{s}\"~{d}", .{ t.text, t.n }),
    }
}

fn showColumn(arena: Allocator, out: *std.ArrayList(u8), col: ?Column) Allocator.Error!void {
    if (col) |c| try out.appendSlice(arena, switch (c) {
        .title => "title:",
        .body => "body:",
    });
}

fn showUnit(arena: Allocator, out: *std.ArrayList(u8), u: Unit) Allocator.Error!bool {
    switch (u) {
        .term => |t| {
            // A term with nothing searchable in it is not shown.
            if (!Lexer.hasWordChar(t.text)) return false;
            try showColumn(arena, out, t.column);
            try showTerm(arena, out, t);
            return true;
        },
        .group => |g| {
            const mark = out.items.len;
            try showColumn(arena, out, g.column);
            try out.append(arena, '(');
            if (!try showOr(arena, out, g.node)) {
                out.items.len = mark;
                return false;
            }
            try out.append(arena, ')');
            return true;
        },
    }
}

fn showAnd(arena: Allocator, out: *std.ArrayList(u8), a: *const And) Allocator.Error!bool {
    const mark = out.items.len;
    var wrote: usize = 0;
    for (a.positive.items) |u| {
        const at = out.items.len;
        if (wrote > 0) try out.appendSlice(arena, " AND ");
        if (try showUnit(arena, out, u)) wrote += 1 else out.items.len = at;
    }
    if (wrote == 0) {
        out.items.len = mark;
        return false;
    }
    for (a.negative.items) |u| {
        const at = out.items.len;
        try out.appendSlice(arena, " NOT ");
        if (!try showUnit(arena, out, u)) out.items.len = at;
    }
    return true;
}

fn showOr(arena: Allocator, out: *std.ArrayList(u8), o: *const Or) Allocator.Error!bool {
    var wrote: usize = 0;
    for (o.branches.items) |b| {
        const at = out.items.len;
        if (wrote > 0) try out.appendSlice(arena, " OR ");
        if (try showAnd(arena, out, b)) wrote += 1 else out.items.len = at;
    }
    return wrote > 0;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn expectFts(text: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), text);
    try testing.expectEqualStrings(want, p.fts);
}

fn ftsWith(arena: Allocator, lex: *const lexicon.Lexicon, text: []const u8) ![]const u8 {
    return (try parseWith(arena, text, .{ .lexicon = lex })).fts;
}

test "stop words are left out, unless nothing else is left; synonyms widen a word" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lex: lexicon.Lexicon = .{};
    var problem: lexicon.Problem = .{};
    try lexicon.addStopWords(a, &lex, "the\nof\n", &problem);
    try lexicon.addSynonyms(a, &lex, "car, auto, motor car\n", &problem);

    try testing.expectEqualStrings("\"history\" AND \"Rome\"", try ftsWith(a, &lex, "the history of Rome"));
    try testing.expectEqualStrings("\"the\" AND \"of\"", try ftsWith(a, &lex, "the of")); // only stop words: kept
    try testing.expectEqualStrings("\"the end\"", try ftsWith(a, &lex, "\"the end\"")); // inside a phrase: kept
    try testing.expectEqualStrings("(\"car\" OR \"auto\" OR \"motor car\") AND \"repair\"", try ftsWith(a, &lex, "car repair"));
    try testing.expectEqualStrings("title : (\"car\" OR \"auto\" OR \"motor car\")", try ftsWith(a, &lex, "title:car"));
    // The readable form shows the query as typed, without the expansions.
    const p = try parseWith(a, "the car", .{ .lexicon = &lex });
    try testing.expectEqualStrings("the AND car", p.shown);
    // Without a lexicon nothing changes.
    try expectFts("the history of Rome", "\"the\" AND \"history\" AND \"of\" AND \"Rome\"");
}

test "plain words and phrases behave as before" {
    try expectFts("  hello   world ", "\"hello\" AND \"world\"");
    try expectFts("\"hello world\" x", "\"hello world\" AND \"x\"");
    try expectFts("\"unterminated phrase", "\"unterminated phrase\"");
    try expectFts("café", "\"café\"");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), "linux wayland \"window manager\"");
    try testing.expect(!p.advanced);
    try testing.expectEqualStrings("linux AND wayland AND \"window manager\"", p.shown);
}

test "AND, OR, NOT, signs and grouping" {
    try expectFts("linux AND wayland", "\"linux\" AND \"wayland\"");
    try expectFts("linux OR bsd", "\"linux\" OR \"bsd\"");
    try expectFts("linux NOT android", "(\"linux\") NOT (\"android\")");
    try expectFts("linux -android", "(\"linux\") NOT (\"android\")");
    try expectFts("+linux +wayland", "\"linux\" AND \"wayland\"");
    try expectFts("(linux OR bsd) AND kernel", "(\"linux\" OR \"bsd\") AND \"kernel\"");
    try expectFts("linux wayland OR bsd", "\"linux\" AND \"wayland\" OR \"bsd\""); // AND binds tighter
    try expectFts("a -b -c", "(\"a\") NOT (\"b\" OR \"c\")");
    try expectFts("a NOT (b OR c)", "(\"a\") NOT ((\"b\" OR \"c\"))");
    try expectFts("kernel -(android OR ios)", "(\"kernel\") NOT ((\"android\" OR \"ios\"))");
}

test "lower-case operators are words; quoted operators are words; a hyphen inside a word is kept" {
    try expectFts("linux and bsd", "\"linux\" AND \"and\" AND \"bsd\"");
    try expectFts("\"AND\" or", "\"AND\" AND \"or\"");
    try expectFts("e-mail x-ray", "\"e-mail\" AND \"x-ray\"");
    try expectFts("a - b", "\"a\" AND \"b\"");
}

test "prefix, proximity and fuzzy" {
    try expectFts("comp*", "\"comp\"*");
    try expectFts("\"window manager\"~5", "NEAR(\"window\" \"manager\", 5)");
    try expectFts("\"window manager\"~500", "NEAR(\"window\" \"manager\", 50)"); // capped
    try expectFts("\"solo\"~3", "\"solo\"");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), "compositor~");
    try testing.expect(p.advanced);
    // The word itself, a deletion, a swap, a substitution and an insertion are all there.
    for ([_][]const u8{ "\"compositor\"", "\"compsitor\"", "\"comopsitor\"", "\"compositer\"", "\"compositors\"" }) |v| {
        try testing.expect(std.mem.indexOf(u8, p.fts, v) != null);
    }
    try testing.expectEqualStrings("compositor~", p.shown);
    // Short words, long words and non-ASCII words are not expanded.
    try expectFts("ab~", "\"ab\"");
    try expectFts("extraordinarily~", "\"extraordinarily\"");
    try expectFts("café~", "\"café\"");
}

test "fuzzy_words expands plain words only, and says whether it did" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parseWith(a, "wayland \"exact phrase\" pre* ab -android", .{ .fuzzy_words = true });
    try testing.expect(p.fuzzy_applied);
    try testing.expect(p.advanced); // from the - and pre*, not from fuzzy_words
    try testing.expect(std.mem.indexOf(u8, p.fts, "\"wayalnd\"") != null); // a swap of the word
    try testing.expect(std.mem.indexOf(u8, p.fts, "\"exact phrase\"") != null);
    try testing.expect(std.mem.indexOf(u8, p.fts, "\"pre\"*") != null);
    try testing.expect(std.mem.indexOf(u8, p.fts, "\"ab\"") != null); // too short to expand
    try testing.expectEqualStrings("wayland~ AND \"exact phrase\" AND pre* AND ab NOT android~", p.shown);
    // Nothing to expand: not applied, and the plain parse is the same as before.
    const none = try parseWith(a, "ab \"a phrase\" x*", .{ .fuzzy_words = true });
    try testing.expect(!none.fuzzy_applied);
    const plain = try parse(a, "wayland");
    try testing.expect(!plain.fuzzy_applied);
    try testing.expect(!plain.advanced);
}

fn parseNow(text: []const u8, now: i64, arena: Allocator) !Parsed {
    return parseWith(arena, text, .{ .now = now });
}

test "filters: text fields, negation, quoting, aliases" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a, "kernel ext:PDF -domain:Example.org author:\"Jo Smith\" tag:Linux site:docs.rs lang:en type:pdf source:notes mime:image/*");
    try testing.expectEqualStrings("\"kernel\"", p.fts);
    try testing.expect(p.advanced);
    try testing.expectEqual(@as(usize, 9), p.filters.len);
    try testing.expectEqual(search.FilterField.ext, p.filters[0].field);
    try testing.expectEqualStrings("pdf", p.filters[0].text); // lower-cased
    try testing.expectEqual(search.FilterField.domain, p.filters[1].field);
    try testing.expect(p.filters[1].negate);
    try testing.expectEqualStrings("example.org", p.filters[1].text);
    try testing.expectEqualStrings("Jo Smith", p.filters[2].text); // a quoted value keeps its spaces and case
    try testing.expectEqualStrings("linux", p.filters[3].text);
    try testing.expectEqual(search.FilterField.domain, p.filters[4].field); // site: is domain:
    try testing.expectEqual(search.FilterField.kind, p.filters[6].field); // type: is kind:
    try testing.expectEqualStrings("image/*", p.filters[8].text);
    try testing.expectEqualStrings("kernel ext:PDF -domain:Example.org author:Jo Smith tag:Linux site:docs.rs lang:en type:pdf source:notes mime:image/*", p.shown);
}

test "filters: sizes and dates, ranges, relative spans" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day = 86400;
    const jan1 = 20454 * day; // 2026-01-01 00:00 UTC
    var p = try parseNow("x size:>1mb size:<=10k size:1kb..2kb", 0, a);
    try testing.expectEqual(@as(?i64, (1 << 20) + 1), p.filters[0].min);
    try testing.expectEqual(@as(?i64, 10 * 1024), p.filters[1].max);
    try testing.expectEqual(@as(?i64, 1024), p.filters[2].min);
    try testing.expectEqual(@as(?i64, 2048), p.filters[2].max);

    p = try parseNow("x modified:>2026-01-01 created:2026-01 indexed:2025..2026-02-03 modified:<=2026-01-01", 0, a);
    try testing.expectEqual(@as(?i64, jan1 + day), p.filters[0].min); // after that day
    try testing.expectEqual(@as(?i64, jan1), p.filters[1].min); // the whole month
    try testing.expectEqual(@as(?i64, jan1 + 31 * day - 1), p.filters[1].max);
    try testing.expectEqual(@as(?i64, 20089 * day), p.filters[2].min); // 2025-01-01
    try testing.expectEqual(@as(?i64, (jan1 + 33 * day) + day - 1), p.filters[2].max); // end of 2026-02-03
    try testing.expectEqual(@as(?i64, jan1 + day - 1), p.filters[3].max);

    // Relative spans need a clock.
    p = try parseNow("x modified:7d", jan1, a);
    try testing.expectEqual(@as(?i64, jan1 - 7 * day), p.filters[0].min);
    p = try parseNow("x modified:7d", 0, a);
    try testing.expectEqual(@as(usize, 0), p.filters.len); // not understood: searched as text
    try testing.expectEqualStrings("\"x\" AND \"modified:7d\"", p.fts);
}

test "filters alone are a search; negated filters alone are not; bad values are text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const only = try parse(a, "ext:pdf");
    try testing.expectEqualStrings("", only.fts);
    try testing.expectEqual(@as(usize, 1), only.filters.len);
    try testing.expectEqualStrings("ext:pdf", only.shown);
    try testing.expectError(error.EmptyQuery, parse(a, "-ext:pdf"));
    try testing.expectError(error.EmptyQuery, parse(a, "NOT type:image"));
    for ([_][]const u8{ "size:big", "modified:yesterday", "ext:", "ext:toolongextension", "domain:bad_domain!", "created:2026-13" }) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        const p = try parse(a, q);
        try testing.expectEqual(@as(usize, 0), p.filters.len);
        try testing.expect(p.fts.len > 0); // searched as ordinary text
    }
    // Unknown keys stay ordinary text, as before.
    const unknown = try parse(a, "color:red");
    try testing.expectEqualStrings("\"color:red\"", unknown.fts);
    try testing.expectEqual(@as(usize, 0), unknown.filters.len);
}

test "meta fields and columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a, "x meta.Camera:ACME field.page-count:12");
    try testing.expectEqual(search.FilterField.meta, m.filters[0].field);
    try testing.expectEqualStrings("camera", m.filters[0].key);
    try testing.expectEqualStrings("acme", m.filters[0].text);
    try testing.expectEqualStrings("page-count", m.filters[1].key);

    // Columns restrict a term or a group to the title or the body.
    const c1 = try parse(a, "title:kernel body:module");
    try testing.expectEqualStrings("title : \"kernel\" AND body : \"module\"", c1.fts);
    const c2 = try parse(a, "title:\"window manager\" title:(linux OR bsd)");
    try testing.expectEqualStrings("title : \"window manager\" AND title : (\"linux\" OR \"bsd\")", c2.fts);
    try testing.expectEqualStrings("title:\"window manager\" AND title:(linux OR bsd)", c2.shown);
    const c3 = try parse(a, "x title:");
    try testing.expectEqualStrings("\"x\"", c3.fts); // a dangling column restricts nothing
}

test "syntax cannot reach FTS5: operators, column filters and quotes are inert" {
    try expectFts("title:foo", "title : \"foo\""); // a column restriction the parser itself writes
    try expectFts("bogus:foo", "\"bogus:foo\""); // any other key: is just text
    try expectFts("title:\"a\" : x", "title : \"a\" AND \"x\"");
    try expectFts("^start", "\"^start\"");
    try expectFts("NEAR(a b)", "\"NEAR\" AND (\"a\" AND \"b\")");
    try expectFts("a\"b", "\"a\" AND \"b\"");
    try expectFts("\"he said \"\"hi\"\"\"", "\"he said \" AND \"hi\"");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.EmptyQuery, parse(arena.allocator(), "*")); // nothing searchable
}

test "forgiving: stray and missing parentheses, dangling operators" {
    try expectFts("(linux OR bsd", "(\"linux\" OR \"bsd\")");
    try expectFts("linux) bsd", "\"linux\" AND \"bsd\"");
    try expectFts("linux AND", "\"linux\"");
    try expectFts("OR linux", "\"linux\"");
    try expectFts("linux OR NOT android", "\"linux\"");
    try expectFts("a OR (-b)", "\"a\"");
    {
        // Nesting past the limit is flattened, never refused or unbounded.
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const deep = try parse(arena.allocator(), "((((((((((((a))))))))))))");
        try testing.expect(std.mem.indexOf(u8, deep.fts, "\"a\"") != null);
        var open: usize = 0;
        for (deep.fts) |ch| open += @intFromBool(ch == '(');
        try testing.expect(open <= max_depth);
    }
}

test "no positive term is an empty query; limits are enforced" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "   ", "!!! ...", "-android", "NOT android", "-a -b", "()", "AND OR NOT", "\"\"" }) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        try testing.expectError(error.EmptyQuery, parse(a, q));
    }
    try testing.expectError(error.InvalidQuery, parse(a, "x\x00y"));
    const long = try a.alloc(u8, max_query_bytes + 1);
    @memset(long, 'a');
    try testing.expectError(error.InvalidQuery, parse(a, long));
    try testing.expectError(error.InvalidQuery, parse(a, "a b c d e f g h i j k l m n o p q r s t u v w x y z aa bb cc dd ee ff gg"));
    // Many fuzzy words stay under the expression cap or are refused, never unbounded.
    var many: std.ArrayList(u8) = .empty;
    for (0..30) |_| try many.appendSlice(a, "abcdefghijkl~ ");
    if (parse(a, many.items)) |p| {
        try testing.expect(p.fts.len <= max_expression_bytes);
    } else |e| try testing.expectEqual(error.InvalidQuery, e);
}

test "random queries never crash and always give balanced, quote-safe output" {
    var prng = std.Random.DefaultPrng.init(0x9a11);
    const rnd = prng.random();
    const pieces = [_][]const u8{ "a", "bb", "AND", "OR", "NOT", "(", ")", "\"", "~", "~3", "*", "+", "-", " ", " ", "x~", "pre*", "\"p q\"~2", "é", "title:", "NEAR", ":" };
    for (0..3000) |_| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var q: std.ArrayList(u8) = .empty;
        for (0..rnd.uintLessThan(usize, 14) + 1) |_| try q.appendSlice(arena.allocator(), pieces[rnd.uintLessThan(usize, pieces.len)]);
        const p = parse(arena.allocator(), q.items) catch continue;
        // Outside quoted strings, only the operators this module emits may appear.
        var in_quote = false;
        var depth: i32 = 0;
        var i: usize = 0;
        while (i < p.fts.len) : (i += 1) {
            const ch = p.fts[i];
            if (ch == '"') {
                if (in_quote and i + 1 < p.fts.len and p.fts[i + 1] == '"') {
                    i += 1; // a doubled quote inside a string
                    continue;
                }
                in_quote = !in_quote;
                continue;
            }
            if (in_quote) continue;
            switch (ch) {
                '(' => depth += 1,
                ')' => depth -= 1,
                // The only words the parser writes outside quotes: AND OR NOT NEAR title body.
                ' ', '*', ',', ':', '0'...'9', 'A', 'N', 'D', 'O', 'R', 'T', 'E', 'a'...'z' => {},
                else => return error.UnexpectedCharacterOutsideQuotes,
            }
            try testing.expect(depth >= 0);
        }
        try testing.expect(!in_quote);
        try testing.expectEqual(@as(i32, 0), depth);
    }
}

const CommonSet = struct {
    words: []const []const u8,
    fn is(ctx: *anyopaque, word: []const u8) bool {
        const self: *const CommonSet = @ptrCast(@alignCast(ctx));
        for (self.words) |w| if (std.ascii.eqlIgnoreCase(w, word)) return true;
        return false;
    }
};

test "very common words are not required when the query has other words; the page can say which" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var set: CommonSet = .{ .words = &.{ "to", "in", "the" } };
    const common: Common = .{ .ctx = &set, .isCommon = CommonSet.is };
    const p = try parseWith(a, "how to program in C", .{ .common = common });
    // "how" is a question word, "to" and "in" are very common: none of them is required.
    try testing.expectEqualStrings("\"program\" AND \"C\"", p.fts);
    try testing.expectEqual(@as(usize, 3), p.ignored.len);
    try testing.expectEqualStrings("how", p.ignored[0]);
    try testing.expectEqualStrings("to", p.ignored[1]);
    try testing.expectEqualStrings("in", p.ignored[2]);
    try testing.expect(!p.heavy);
    // The words to find in an excerpt are the ones searched for (lower case), not the left out ones.
    try testing.expectEqual(@as(usize, 2), p.terms.len);
    try testing.expectEqualStrings("program", p.terms[0].text);
    try testing.expectEqualStrings("c", p.terms[1].text);
    // Question words go even where the index has not said they are common, and a query of them alone is searched as typed.
    var none: CommonSet = .{ .words = &.{} };
    const q2 = try parseWith(a, "what is a monad", .{ .common = .{ .ctx = &none, .isCommon = CommonSet.is } });
    try testing.expectEqualStrings("\"monad\"", q2.fts);
    try testing.expectEqual(@as(usize, 3), q2.ignored.len);
    const only_q = try parseWith(a, "what is", .{ .common = .{ .ctx = &none, .isCommon = CommonSet.is } });
    try testing.expectEqualStrings("\"what\" AND \"is\"", only_q.fts);
    // A quoted phrase is exact, a word someone excludes stays excluded, a title-only word is kept.
    const phrase = try parseWith(a, "\"how to\" program", .{ .common = common });
    try testing.expect(std.mem.indexOf(u8, phrase.fts, "\"how to\"") != null and phrase.ignored.len == 0);
    const neg = try parseWith(a, "program -in", .{ .common = common });
    try testing.expect(std.mem.indexOf(u8, neg.fts, "NOT") != null and std.mem.indexOf(u8, neg.fts, "\"in\"") != null);
    const titled = try parseWith(a, "title:the program", .{ .common = common });
    try testing.expect(std.mem.indexOf(u8, titled.fts, "\"the\"") != null);
    // Only very common words: searched after all, and said to be a heavy search.
    const only = try parseWith(a, "to the", .{ .common = common });
    try testing.expectEqualStrings("\"to\" AND \"the\"", only.fts);
    try testing.expect(only.heavy and only.ignored.len == 0);
    // Without the callback every word is required, as typed.
    const plain = try parseWith(a, "how to program in C", .{});
    try testing.expectEqualStrings("\"how\" AND \"to\" AND \"program\" AND \"in\" AND \"C\"", plain.fts);
}

const FormsSet = struct {
    words: []const []const u8,
    fn find(ctx: *anyopaque, arena: Allocator, stem: []const u8, limit: u32) Allocator.Error![]const []const u8 {
        _ = arena;
        _ = limit;
        _ = stem;
        const self: *const FormsSet = @ptrCast(@alignCast(ctx));
        return self.words;
    }
};

test "word forms: a plain word is also the other forms of it that the index has, each as its own word" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var set: FormsSet = .{ .words = &.{ "programming", "programs", "programmatic", "program", "progress" } };
    const forms: Forms = .{ .ctx = &set, .f = FormsSet.find };
    const p = try parseWith(a, "how to program in C", .{ .common = .{ .ctx = @constCast(&CommonSet{ .words = &.{} }), .isCommon = CommonSet.is }, .forms = forms });
    // The typed word first, then its forms (not "programmatic" or "progress"), then the short word as typed.
    try testing.expectEqualStrings("(\"program\" OR \"programming\" OR \"programs\") AND \"C\"", p.fts);
    try testing.expectEqual(@as(usize, 4), p.terms.len);
    try testing.expectEqualStrings("program", p.terms[0].text);
    // Nothing found beyond the word itself: it is searched as typed. Phrases and words to leave out stay as typed.
    var none: FormsSet = .{ .words = &.{"program"} };
    const alone = try parseWith(a, "program", .{ .forms = .{ .ctx = &none, .f = FormsSet.find } });
    try testing.expectEqualStrings("\"program\"", alone.fts);
    const phrase = try parseWith(a, "\"program\" -programming", .{ .forms = forms });
    try testing.expect(std.mem.indexOf(u8, phrase.fts, "NOT (\"programming\")") != null and std.mem.indexOf(u8, phrase.fts, " OR ") == null);
    // Off by default.
    const plain = try parseWith(a, "programming", .{});
    try testing.expectEqualStrings("\"programming\"", plain.fts);
}

test "a size past what a number holds is not a size, and does not crash" {
    try std.testing.expect(parseSize("10000000000gb") == null);
    try std.testing.expectEqual(@as(?i64, 2 << 30), parseSize("2gb"));
}

test "a statute citation is searched as the citation, not as loose numbers" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cases = [_][2][]const u8{
        .{ "18 U.S.C. \u{a7} 4", "\"18 u s c 4\"" },
        .{ "what is 42 USC 1983(a)(1)?", "what is \"42 u s c 1983\"?" },
        .{ "5 U.S.C. App. 2", "\"5 u s c app 2\"" },
        .{ "MCL 750.1", "\"mcl 750 1\"" },
        .{ "M.C.L. \u{a7} 750.543a and theft", "\"mcl 750 543a\" and theft" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try quoteStatutes(a, c[0]));
    for ([_][]const u8{ "1983 USC trojans", "\"18 U.S.C. 4\"", "MCL tear", "12 angry men" }) |same| try std.testing.expectEqualStrings(same, try quoteStatutes(a, same));
    try std.testing.expectEqualStrings("\"liberty\"", (try parse(a, "\u{a7} liberty")).fts);
}

test "a section is found however it is written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "42 usc sec 1983", "42 USC secs. 1983", "42 U.S. Code 1983", "42 U.S.C \u{a7}\u{a7}1983" }) |text|
        try std.testing.expectEqualStrings("\"42 u s c 1983\"", try quoteStatutes(a, text));
    try std.testing.expectEqualStrings("(\"para 3\" OR \"paragraph 3\" OR \"par 3\" OR \"3\")", try quoteStatutes(a, "\u{b6} 3"));
    try std.testing.expectEqualStrings("(\"art IV\" OR \"article IV\")", try quoteStatutes(a, "Art. IV"));
    try std.testing.expectEqualStrings("Roe (\"v\" OR \"vs\" OR \"versus\") Wade", try quoteStatutes(a, "Roe vs. Wade"));
    for ([_][]const u8{ "modern art 1920", "article five", "vitamin v" }) |same| try std.testing.expectEqualStrings(same, try quoteStatutes(a, same));
    const want = "(\"sec 5\" OR \"section 5\" OR \"u s c 5\" OR \"5\")";
    for ([_][]const u8{ "\u{a7} 5", "\u{a7}5", "sec 5", "Sec. 5", "sec.5", "Section 5(a)" }) |text|
        try std.testing.expectEqualStrings(want, try quoteStatutes(a, text));
    for ([_][]const u8{ "second 5", "a section of the park", "sec" }) |same|
        try std.testing.expectEqualStrings(same, try quoteStatutes(a, same));
}

test "Michigan statutes are the same however the code is named" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "MCL 750.1", "M.C.L.A. 750.1", "Mich. Comp. Laws \u{a7} 750.1", "Mich. Comp. Laws Ann. \u{a7} 750.1", "Michigan Compiled Laws sec 750.1", "michigan compiled law 750.1" }) |text|
        try std.testing.expectEqualStrings("\"mcl 750 1\"", try quoteStatutes(a, text));
}

test "court rules and amendments are found however they are written" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "MCR 2.116(C)(10)", "M.C.R. 2.116", "mcr 2.116", "Mich. Ct. R. 2.116(C)" }) |written| {
        const r = (try referenceAt(a, written)).?;
        try std.testing.expectEqualStrings("\"mcr 2 116\" OR \"michigan court rule 2 116\"", r.names);
        try std.testing.expectEqual(written.len, r.len);
    }
    try std.testing.expect(std.mem.indexOf(u8, (try referenceAt(a, "Fed. R. Civ. P. 12(b)(1)")).?.names, "\"frcp 12\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try referenceAt(a, "FRE 404")).?.names, "\"fed r evid 404\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try referenceAt(a, "MRE 404(b)")).?.names, "\"mre 404\"") != null);
    for ([_][]const u8{ "14th Amendment", "Fourteenth Amendment", "amend. XIV", "Amendment 14" }) |written| {
        const r = (try referenceAt(a, written)).?;
        try std.testing.expect(std.mem.startsWith(u8, r.names, "\"fourteenth amendment\""));
        try std.testing.expectEqual(written.len, r.len);
    }
    for ([_][]const u8{ "free 5", "MCR was amended", "amendment to the lease", "amendment 40", "first amendments" }) |plain|
        try std.testing.expect((try referenceAt(a, plain)) == null);
}
