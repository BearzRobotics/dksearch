//! A table of authorities from a draft's pages (docs/decisions/0117): the cases, constitutions, statutes, rules and
//! other authorities it cites, and the pages each is cited on. How the table looks, and what else counts as an
//! authority, is a style written in TOML; the built-in styles are written the same way as a person's own.
//!
//! Citations are found by their form, never by a model. What is found is offered for review before the table is made.

const std = @import("std");
const Allocator = std.mem.Allocator;
const toml = @import("toml");

pub const Section = struct {
    title: []const u8,
    /// The kinds of authority listed under it.
    holds: []const []const u8,
};

/// An authority of the style's own: `Exhibit A`, or a treatise named in full.
pub const Custom = struct {
    kind: []const u8,
    written: []const []const u8,
    /// False when the words themselves are the authority.
    numbered: bool = true,
};

pub const Names = enum { italic, underline, plain };

pub const Style = struct {
    name: []const u8 = "Custom",
    heading: []const u8 = "TABLE OF AUTHORITIES",
    /// At this many pages `passim` is written instead; 0 never.
    passim: u32 = 0,
    /// `3-5` for pages 3, 4 and 5.
    ranges: bool = false,
    /// List `MCL 750.81(2)` apart from `MCL 750.81`.
    subsections: bool = false,
    case_names: Names = .italic,
    sections: []const Section = &.{},
    custom: []const Custom = &.{},
    /// Reporters besides those known, as written: `T.C.`.
    reporters: []const []const u8 = &.{},
};

pub const Builtin = struct { id: []const u8, text: []const u8 };

pub const builtins = [_]Builtin{
    .{ .id = "michigan", .text =
    \\# Michigan: an index of authorities as MCR 7.212(C)(3) asks for it: cases in alphabetical
    \\# order, then all other authorities, each with every page it is on (so no "passim").
    \\name = "Michigan"
    \\heading = "INDEX OF AUTHORITIES"
    \\passim = 0
    \\ranges = false
    \\subsections = false
    \\case_names = "italic"        # italic, underline or plain
    \\
    \\[[section]]
    \\title = "Cases"
    \\holds = ["cases"]
    \\[[section]]
    \\title = "Constitutional Provisions"
    \\holds = ["constitutions"]
    \\[[section]]
    \\title = "Statutes"
    \\holds = ["statutes"]
    \\[[section]]
    \\title = "Court Rules"
    \\holds = ["rules"]
    \\[[section]]
    \\title = "Other Authorities"
    \\holds = ["regulations", "other"]
    \\
    },
    .{ .id = "indigo", .text =
    \\# Indigo Book citation forms, laid out as federal briefs usually are. The Indigo Book says
    \\# how to write a citation; passim and page ranges are custom, so change them to suit your court.
    \\name = "Indigo Book"
    \\heading = "TABLE OF AUTHORITIES"
    \\passim = 6
    \\ranges = true
    \\subsections = false
    \\case_names = "italic"
    \\
    \\[[section]]
    \\title = "Cases"
    \\holds = ["cases"]
    \\[[section]]
    \\title = "Constitutional Provisions"
    \\holds = ["constitutions"]
    \\[[section]]
    \\title = "Statutes"
    \\holds = ["statutes"]
    \\[[section]]
    \\title = "Rules"
    \\holds = ["rules"]
    \\[[section]]
    \\title = "Regulations"
    \\holds = ["regulations"]
    \\[[section]]
    \\title = "Other Authorities"
    \\holds = ["other"]
    \\
    \\# Your own authorities are added like this:
    \\# [[authority]]
    \\# kind = "other"
    \\# written = ["Black's Law Dictionary"]
    \\# numbered = false          # true when a number or letter follows, as in "Exhibit A"
    \\
    },
};

pub fn builtin(id: []const u8) ?Builtin {
    for (builtins) |b| if (std.mem.eql(u8, b.id, id)) return b;
    return null;
}

pub const StyleError = error{ BadStyle, OutOfMemory };

/// The style `text` describes. `why` is set when it cannot be read.
pub fn parseStyle(arena: Allocator, text: []const u8, why: *[]const u8) StyleError!Style {
    var diag: toml.Diagnostic = .{};
    const document = toml.Document.parse(arena, text, .{}, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            why.* = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ diag.line, diag.message });
            return error.BadStyle;
        },
    };
    const root = document.root;
    var style: Style = .{};
    var it = root.entries.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "name") and v == .string) {
            style.name = try arena.dupe(u8, v.string);
        } else if (std.mem.eql(u8, key, "heading") and v == .string) {
            style.heading = try arena.dupe(u8, v.string);
        } else if (std.mem.eql(u8, key, "passim") and v == .integer and v.integer >= 0 and v.integer <= 1000) {
            style.passim = @intCast(v.integer);
        } else if (std.mem.eql(u8, key, "ranges") and v == .boolean) {
            style.ranges = v.boolean;
        } else if (std.mem.eql(u8, key, "subsections") and v == .boolean) {
            style.subsections = v.boolean;
        } else if (std.mem.eql(u8, key, "case_names") and v == .string) {
            style.case_names = std.meta.stringToEnum(Names, v.string) orelse return bad(arena, why, "case_names is italic, underline or plain");
        } else if (std.mem.eql(u8, key, "reporters")) {
            style.reporters = try strings(arena, v) orelse return bad(arena, why, "reporters is a list of words");
        } else if (std.mem.eql(u8, key, "section") and v == .array) {
            var sections: std.ArrayList(Section) = .empty;
            for (v.array.items.items) |item| {
                if (item != .table) return bad(arena, why, "a section is written [[section]]");
                const title = item.table.get("title") orelse return bad(arena, why, "a section needs a title");
                const holds = item.table.get("holds") orelse return bad(arena, why, "a section needs holds");
                if (title != .string) return bad(arena, why, "a section's title is text");
                try sections.append(arena, .{ .title = try arena.dupe(u8, title.string), .holds = try strings(arena, holds) orelse return bad(arena, why, "holds is a list of kinds") });
            }
            style.sections = sections.items;
        } else if (std.mem.eql(u8, key, "authority") and v == .array) {
            var custom: std.ArrayList(Custom) = .empty;
            for (v.array.items.items) |item| {
                if (item != .table) return bad(arena, why, "an authority is written [[authority]]");
                const kind = item.table.get("kind") orelse return bad(arena, why, "an authority needs a kind");
                const written = item.table.get("written") orelse return bad(arena, why, "an authority needs written");
                if (kind != .string) return bad(arena, why, "an authority's kind is text");
                var numbered = true;
                if (item.table.get("numbered")) |n| {
                    if (n != .boolean) return bad(arena, why, "numbered is true or false");
                    numbered = n.boolean;
                }
                const forms = try strings(arena, written) orelse return bad(arena, why, "written is a list of words");
                for (forms) |f| if (f.len < 2) return bad(arena, why, "each written form needs two characters or more");
                try custom.append(arena, .{ .kind = try arena.dupe(u8, kind.string), .written = forms, .numbered = numbered });
            }
            style.custom = custom.items;
        } else {
            return bad(arena, why, try std.fmt.allocPrint(arena, "`{s}` is not a setting, or has the wrong type of value", .{key}));
        }
    }
    if (style.sections.len == 0) return bad(arena, why, "a style needs at least one [[section]]");
    return style;
}

fn bad(arena: Allocator, why: *[]const u8, message: []const u8) StyleError {
    why.* = try arena.dupe(u8, message);
    return error.BadStyle;
}

fn strings(arena: Allocator, v: toml.Value) Allocator.Error!?[]const []const u8 {
    if (v != .array) return null;
    const out = try arena.alloc([]const u8, v.array.items.items.len);
    for (out, v.array.items.items) |*d, item| {
        if (item != .string) return null;
        d.* = try arena.dupe(u8, item.string);
    }
    return out;
}

// ---------------------------------------------------------------- finding citations

const Form = enum { number, constitution };

const Written = struct {
    kind: []const u8,
    written: []const u8,
    /// Spellings of one code share this.
    code: []const u8,
    /// `42 U.S.C.`: a title number stands before.
    titled: bool = false,
    form: Form = .number,
    numbered: bool = true,
};

fn w(kind: []const u8, code: []const u8, written: []const u8) Written {
    return .{ .kind = kind, .written = written, .code = code };
}
fn titled(kind: []const u8, code: []const u8, written: []const u8) Written {
    return .{ .kind = kind, .written = written, .code = code, .titled = true };
}
fn constitution(code: []const u8, written: []const u8) Written {
    return .{ .kind = "constitutions", .written = written, .code = code, .form = .constitution };
}

const known = [_]Written{
    w("statutes", "mcl", "MCL"),                        w("statutes", "mcl", "MCLA"),
    w("statutes", "mcl", "M.C.L."),                     w("statutes", "mcl", "Mich. Comp. Laws"),
    w("statutes", "mcl", "Mich Comp Laws"),             titled("statutes", "usc", "U.S.C."),
    titled("statutes", "usc", "USC"),                   titled("statutes", "usc", "U.S.C.A."),
    titled("statutes", "usc", "USCA"),                  titled("statutes", "usc", "U.S.C.S."),
    titled("statutes", "pa", "PA"),                     titled("statutes", "pa", "P.A."),
    w("statutes", "publ", "Pub. L. No."),               w("statutes", "publ", "Pub. L."),
    w("statutes", "publ", "Pub L"),                     titled("regulations", "cfr", "C.F.R."),
    titled("regulations", "cfr", "CFR"),                w("regulations", "miac", "Mich Admin Code, R"),
    w("regulations", "miac", "Mich. Admin. Code R."),   w("rules", "mcr", "MCR"),
    w("rules", "mre", "MRE"),                           w("rules", "mrpc", "MRPC"),
    w("rules", "frcp", "Fed. R. Civ. P."),              w("rules", "frcp", "Fed R Civ P"),
    w("rules", "frcrp", "Fed. R. Crim. P."),            w("rules", "frcrp", "Fed R Crim P"),
    w("rules", "frap", "Fed. R. App. P."),              w("rules", "frap", "Fed R App P"),
    w("rules", "fre", "Fed. R. Evid."),                 w("rules", "fre", "Fed R Evid"),
    constitution("us", "U.S. Const."),                  constitution("us", "U.S. Const"),
    constitution("us", "US Const"),                     constitution("mi", "Mich. Const."),
    constitution("mi", "Mich Const"),                   constitution("mi", "Const. 1963"),
    constitution("mi", "Const 1963"),
    // Jury instructions.
    w("other", "mcivji", "M Civ JI"),                   w("other", "mcivji", "M. Civ. J.I."),
    w("other", "mcivji", "Mich Civ JI"),                w("other", "mcrimji", "M Crim JI"),
    w("other", "mcrimji", "M. Crim. J.I."),             w("other", "mcrimji", "Mich Crim JI"),
    w("other", "sji", "SJI"),                           w("other", "sji2d", "SJI2d"),
    w("other", "cji", "CJI"),                           w("other", "cji2d", "CJI2d"),
};

/// Reporters, without their full stops and spaces.
const reporters = [_][]const u8{
    "us",     "sct",    "led",    "led2d",  "f",       "f2d",     "f3d",     "f4th",   "fsupp",   "fsupp2d", "fsupp3d", "fsupp4th",
    "fappx",  "fedappx", "br",    "nw",     "nw2d",    "nw3d",    "ne",      "ne2d",   "ne3d",    "p",       "p2d",     "p3d",
    "a",      "a2d",    "a3d",    "se",     "se2d",    "sw",      "sw2d",    "sw3d",   "so",      "so2d",    "so3d",    "wl",
    "mich",   "michapp", "ohiost", "ohiost2d", "ohiost3d", "ill",  "ill2d",   "illapp", "illapp2d", "illapp3d", "ny",    "ny2d",
    "ny3d",   "ad",     "ad2d",   "ad3d",   "cal",     "cal2d",   "cal3d",   "cal4th", "cal5th",  "calrptr", "wis",     "wis2d",
    "pa",     "mass",   "massappct", "va",  "vaapp",   "nj",      "njsuper", "conn",   "wash",    "wash2d",  "washapp", "minn",
    "iowa",   "ind",    "ala",    "ariz",   "ark",     "colo",    "fla",     "ga",     "gaapp",   "kan",     "ky",      "la",
    "md",     "mdapp",  "me",     "miss",   "mo",      "mont",    "nc",      "ncapp",  "nd",      "neb",     "nev",     "nh",
    "nm",     "okla",   "or",     "orapp",  "ri",      "sc",      "sd",      "tenn",   "tex",     "utah",    "vt",      "wva",
    "wyo",
    // The early federal reports, cited by their reporter's name.
    "fcas",   "dall",    "cranch", "wheat", "pet",     "how",     "wall",
};

/// A reporter as compared: lower-case letters and digits alone.
fn plainReporter(out: []u8, text: []const u8) ?[]const u8 {
    var n: usize = 0;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c)) continue;
        if (n == out.len) return null;
        out[n] = std.ascii.toLower(c);
        n += 1;
    }
    return out[0..n];
}

fn isReporter(style: Style, text: []const u8) bool {
    var buf: [24]u8 = undefined;
    const plain = plainReporter(&buf, text) orelse return false;
    // `F`, `P` and `A` are reporters only with their full stop.
    if (plain.len == 1 and std.mem.indexOfScalar(u8, text, '.') == null) return false;
    // So are these, which are also ordinary words.
    for ([_][]const u8{ "how", "pet", "wall" }) |word| {
        if (std.mem.eql(u8, plain, word) and std.mem.indexOfScalar(u8, text, '.') == null) return false;
    }
    // `1974 PA 150` is a Michigan public act; Pennsylvania's reports are `Pa`.
    if (std.mem.eql(u8, text, "PA")) return false;
    for (reporters) |r| if (std.mem.eql(u8, r, plain)) return true;
    for (style.reporters) |r| {
        var other: [24]u8 = undefined;
        if (std.mem.eql(u8, plainReporter(&other, r) orelse continue, plain)) return true;
    }
    return false;
}

const Cited = struct {
    /// Where the reporter citation begins and ends.
    from: usize,
    to: usize,
    volume: []const u8,
    reporter: []const u8,
    /// Null in a short form (`459 Mich at 27`).
    page: ?[]const u8,
};

fn blankOrDigits(t: []const u8, i: usize) usize {
    var n = i;
    if (std.mem.startsWith(u8, t[i..], "___")) {
        while (n < t.len and t[n] == '_') n += 1;
    } else while (n < t.len and std.ascii.isDigit(t[n])) n += 1;
    return n;
}

/// Volume, reporter and page (or `at`) beginning at `i`.
fn reporterAt(style: Style, t: []const u8, i: usize) ?Cited {
    if (i > 0 and t[i - 1] != ' ' and t[i - 1] != '(') return null;
    const volume_end = blankOrDigits(t, i);
    if (volume_end == i or volume_end - i > 6 or volume_end >= t.len or t[volume_end] != ' ') return null;
    const start = volume_end + 1;
    var end = start;
    var best: ?Cited = null;
    var words: usize = 0;
    while (words < 4 and end < t.len) : (words += 1) {
        const word_end = std.mem.indexOfScalarPos(u8, t, end, ' ') orelse break;
        if (words == 0 and !std.ascii.isUpper(t[end])) break;
        const name = t[start..word_end];
        const rest = word_end + 1;
        if (isReporter(style, name)) {
            if (std.mem.startsWith(u8, t[rest..], "at ")) {
                best = .{ .from = i, .to = rest, .volume = t[i..volume_end], .reporter = name, .page = null };
            } else {
                const page_end = blankOrDigits(t, rest);
                if (page_end > rest and (page_end == t.len or !std.ascii.isAlphanumeric(t[page_end])))
                    best = .{ .from = i, .to = page_end, .volume = t[i..volume_end], .reporter = name, .page = t[rest..page_end] };
            }
        }
        end = rest;
    }
    return best;
}

fn oneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, word, x)) return true;
    return false;
}

const abbreviations = [_][]const u8{ "v.", "vs.", "Inc.", "Co.", "Corp.", "Ltd.", "St.", "Ste.", "Mt.", "No.", "Bd.", "Dist.", "Ins.", "Mfg.", "Univ.", "Hosp.", "Ctr.", "Sch.", "Educ.", "Dept.", "Twp.", "Cty.", "Ry.", "Ave.", "Jr.", "Sr.", "Bros.", "Assoc.", "Indus.", "Sys.", "Servs.", "Auth.", "Comm.", "Cmty.", "Mut." };
const joining = [_][]const u8{ "v", "v.", "vs", "vs.", "of", "the", "and", "&", "ex", "rel", "rel.", "for", "de", "la", "van", "von", "der", "du", "re" };
/// Words that introduce a citation and are no part of the name.
const signals = [_][]const u8{ "See", "Also", "See,", "Cf", "Cf.", "Accord", "But", "Compare", "Citing", "Quoting", "E.g.", "E.g.,", "Under", "In", "Following", "Although", "Because", "However", "Moreover", "Thus", "And", "Then", "Here", "As", "Generally", "With", "Since", "While", "When", "Yet", "So", "Nor", "Like", "Unlike", "Indeed", "Further", "Additionally", "First", "Second", "Id.", "also", "see", "The" };

/// Where the case name ending at `end` (the comma after it) begins, or null.
fn nameStart(t: []const u8, end: usize) ?usize {
    var at = end;
    var start = end;
    var count: usize = 0;
    // An initial (`John A. Doe`) is read only after the `v`: before it, it more likely ends a sentence.
    var versus = false;
    // Within parentheses (`Ass'n (Local 2)`), walking back.
    var depth: usize = 0;
    while (at > 0 and count < 16) : (count += 1) {
        const space = std.mem.lastIndexOfScalar(u8, t[0..at], ' ');
        const from = if (space) |s| s + 1 else 0;
        var word = t[from..at];
        if (word.len == 0) break;
        var last = false;
        const closes = std.mem.count(u8, word, ")");
        const opens = std.mem.count(u8, word, "(");
        const within = depth > 0 or closes > 0;
        // A parenthesis closed by this word and never opened before it belongs to an earlier citation.
        if (closes > 0 and depth == 0 and std.mem.lastIndexOfScalar(u8, t[0..from + 1], '(') == null) break;
        depth = (depth + closes) -| opens;
        if (std.mem.indexOfAny(u8, word[0..1], "(\"[") != null) {
            word = word[1..];
            last = !within;
        } else if (std.mem.startsWith(u8, word, "\u{201c}")) {
            word = word[3..];
            last = true;
        }
        if (word.len == 0) break;
        const inner = at == end;
        const tail = word[word.len - 1];
        if (!inner) {
            if (tail == ';' or tail == ':' or tail == '"') break;
            // `(1998)` ends the citation before; `AFL-CIO)` is part of the name.
            if (tail == ')' and yearAt(word, std.mem.indexOfScalar(u8, word, '(') orelse 0) != null) break;
            if (tail == ')' and word.len >= 5 and std.ascii.isDigit(word[word.len - 2])) break;
            // A comma is inside a name only before `Inc.` and the like.
            if (tail == ',') {
                const after = std.mem.trimStart(u8, t[at..end], " ");
                if (!std.mem.startsWith(u8, after, "Inc") and !std.mem.startsWith(u8, after, "LL") and !std.mem.startsWith(u8, after, "Ltd") and !std.mem.startsWith(u8, after, "P.C") and !std.mem.startsWith(u8, after, "PC")) break;
                word = word[0 .. word.len - 1];
                if (word.len == 0) break;
            }
            if (tail == '.' and !oneOf(word, &abbreviations) and (std.ascii.isDigit(word[0]) or std.mem.indexOfScalar(u8, word[0 .. word.len - 1], '.') == null) and !(!versus and word.len == 2 and std.ascii.isUpper(word[0]))) break;
        }
        // A section or page label (`1.2`, `5-6`) is no part of a name.
        if (!inner and std.ascii.isDigit(word[0]) and std.mem.indexOfAny(u8, word, ".-") != null) break;
        // What follows `See` is the name.
        if (!inner and oneOf(word, &.{ "See", "see", "Cf", "Cf.", "Accord" })) break;
        const capital = std.ascii.isUpper(word[0]) or std.ascii.isDigit(word[0]);
        if (!capital and !oneOf(word, &joining)) break;
        // A heading in capitals before the sentence is no part of the name.
        if (!inner and word.len > 4 and allCapitals(word) and !std.mem.startsWith(u8, t[at..], " v")) break;
        start = @intFromPtr(word.ptr) - @intFromPtr(t.ptr);
        versus = versus or oneOf(word, &.{ "v", "v.", "vs", "vs." });
        if (last) break;
        at = space orelse break;
    }
    while (start < end) {
        const word_end = std.mem.indexOfScalarPos(u8, t[0..end], start, ' ') orelse end;
        const word = t[start..word_end];
        const in_re = std.mem.eql(u8, word, "In") and std.mem.startsWith(u8, t[word_end..], " re ");
        const the_people = std.mem.eql(u8, word, "The") and std.mem.startsWith(u8, t[word_end..], " People");
        if (in_re or the_people or (std.ascii.isUpper(word[0]) or std.ascii.isDigit(word[0])) and !oneOf(word, &signals)) break;
        start = @min(end, word_end + 1);
    }
    return if (start < end) start else null;
}

fn allCapitals(word: []const u8) bool {
    var letters = false;
    for (word) |c| {
        if (std.ascii.isLower(c)) return false;
        if (std.ascii.isUpper(c)) letters = true;
    }
    return letters;
}

const Kind = enum { full, short, again };

const Found = struct {
    at: usize,
    how: Kind,
    kind: []const u8 = "",
    key: []const u8 = "",
    /// The entry as the table writes it.
    text: []const u8 = "",
    /// The case name, for short forms.
    name: []const u8 = "",
};

/// Past the pages cited within a case: `, 27-28, n 3`.
fn skipPins(style: Style, t: []const u8, from: usize) usize {
    var i = from;
    while (i < t.len and t[i] == ',') {
        var j = i + 1;
        while (j < t.len and t[j] == ' ') j += 1;
        if (reporterAt(style, t, j) != null) break;
        if (std.mem.startsWith(u8, t[j..], "n ")) j += 2 else if (std.mem.startsWith(u8, t[j..], "n. ")) j += 3;
        if (j >= t.len or !std.ascii.isDigit(t[j])) break;
        while (j < t.len and (std.ascii.isDigit(t[j]) or t[j] == '-')) j += 1;
        while (std.mem.startsWith(u8, t[j..], "\u{2013}")) {
            j += 3;
            while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
        }
        if (std.mem.startsWith(u8, t[j..], " n ")) {
            j += 3;
            while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
        }
        i = j;
    }
    return i;
}

/// `(1998)` or `(CA 6, 2001)` at `i`: the court and year.
fn yearAt(t: []const u8, i: usize) ?[]const u8 {
    var from = i;
    while (from < t.len and t[from] == ' ') from += 1;
    if (from >= t.len or t[from] != '(') return null;
    const close = std.mem.indexOfScalarPos(u8, t, from, ')') orelse return null;
    if (close - from > 80) return null;
    var digits: usize = 0;
    for (t[from..close]) |c| {
        digits = if (std.ascii.isDigit(c)) digits + 1 else 0;
        if (digits == 4) return t[from .. close + 1];
    }
    return null;
}

fn cases(arena: Allocator, style: Style, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    var i: usize = 0;
    while (i < t.len) {
        if (!std.ascii.isDigit(t[i]) and t[i] != '_') {
            i += 1;
            continue;
        }
        const c = reporterAt(style, t, i) orelse {
            i += 1;
            while (i < t.len and (std.ascii.isDigit(t[i]) or t[i] == '_')) i += 1;
            continue;
        };
        var name: []const u8 = "";
        var at = c.from;
        if (c.from >= 2 and t[c.from - 1] == ' ' and t[c.from - 2] == ',') {
            if (nameStart(t, c.from - 2)) |s| {
                name = t[s .. c.from - 2];
                at = s;
            }
        }
        var key_buf: [24]u8 = undefined;
        const rep = plainReporter(&key_buf, c.reporter) orelse "";
        if (c.page == null) {
            try out.append(arena, .{ .at = c.from, .how = .short, .kind = "cases", .key = try std.fmt.allocPrint(arena, "{s} {s}", .{ c.volume, rep }), .name = name });
            i = c.to;
            continue;
        }
        var cite: std.ArrayList(u8) = .empty;
        try cite.appendSlice(arena, t[c.from..c.to]);
        var end = skipPins(style, t, c.to);
        // Other reporters of the same case.
        while (end + 2 < t.len and (t[end] == ';' or t[end] == ',') and t[end + 1] == ' ') {
            const other = reporterAt(style, t, end + 2) orelse break;
            if (other.page == null) break;
            try cite.print(arena, "; {s}", .{t[other.from..other.to]});
            end = skipPins(style, t, other.to);
        }
        const year = yearAt(t, end);
        const key = try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ c.volume, rep, c.page.? });
        // Two slip opinions have no numbers to tell them apart.
        const unique = if (c.volume[0] == '_') try std.fmt.allocPrint(arena, "{s} {s}", .{ key, name }) else key;
        const text = try std.fmt.allocPrint(arena, "{s}{s}{s}{s}{s}", .{ name, if (name.len > 0) ", " else "", cite.items, if (year != null) " " else "", year orelse "" });
        try out.append(arena, .{ .at = at, .how = .full, .kind = "cases", .key = unique, .text = text, .name = name });
        i = end;
    }
    // Opinions not published: `People v Doe, unpublished ... (Docket No. 123456)`.
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, t, from, ", unpublished")) |comma| {
        from = comma + 1;
        const start = nameStart(t, comma) orelse continue;
        const docket = std.mem.indexOfPos(u8, t, comma, "Docket No") orelse continue;
        if (docket - comma > 200) continue;
        const close = std.mem.indexOfScalarPos(u8, t, docket, ')') orelse continue;
        if (close - docket > 60) continue;
        const name = t[start..comma];
        try out.append(arena, .{ .at = start, .how = .full, .kind = "cases", .key = t[docket .. close + 1], .text = t[start .. close + 1], .name = name });
    }
    // `Smith, supra`.
    from = 0;
    while (std.mem.indexOfPos(u8, t, from, ", supra")) |comma| {
        from = comma + 1;
        const start = nameStart(t, comma) orelse continue;
        try out.append(arena, .{ .at = comma, .how = .short, .kind = "cases", .name = t[start..comma] });
    }
}

/// A section or rule number at `i`: its end.
fn numberAt(t: []const u8, i: usize) ?usize {
    var n = i;
    var digits = false;
    while (n < t.len) {
        const c = t[n];
        if (std.ascii.isAlphanumeric(c)) {
            digits = digits or std.ascii.isDigit(c);
            n += 1;
        } else if ((c == '.' or c == '-' or c == ':') and n + 1 < t.len and std.ascii.isAlphanumeric(t[n + 1]) and n > i) {
            n += 1;
        } else if (std.mem.startsWith(u8, t[n..], "\u{2013}") and n > i and n + 3 < t.len and std.ascii.isDigit(t[n + 3])) {
            n += 3;
        } else break;
    }
    if (n == i or n - i > 40) return null;
    if (!digits) {
        // `Exhibit A`
        if (n - i > 2) return null;
        for (t[i..n]) |c| if (!std.ascii.isUpper(c)) return null;
    }
    return n;
}

fn partsAt(t: []const u8, i: usize) usize {
    var n = i;
    while (n < t.len and t[n] == '(') {
        const close = std.mem.indexOfScalarPos(u8, t, n, ')') orelse break;
        if (close - n > 6 or close == n + 1) break;
        n = close + 1;
    }
    return n;
}

fn skipSign(t: []const u8, i: usize) usize {
    var n = i;
    while (n < t.len and t[n] == ' ') n += 1;
    for ([_][]const u8{ "\u{a7}\u{a7}", "\u{a7}", "sec.", "Sec.", "No." }) |sign| if (std.mem.startsWith(u8, t[n..], sign)) {
        n += sign.len;
        break;
    };
    while (n < t.len and t[n] == ' ') n += 1;
    return n;
}

/// `art 1, § 17` or `Am XIV` after a constitution's name: its end.
fn provisionAt(t: []const u8, i: usize) ?usize {
    var n = i;
    var found = false;
    while (true) {
        var j = n;
        while (j < t.len and (t[j] == ' ' or t[j] == ',')) j += 1;
        const words = [_][]const u8{ "art. ", "art ", "Art. ", "Art ", "amend. ", "amend ", "Amend. ", "Amend ", "Am ", "\u{a7} ", "\u{a7}", "cl. ", "cl " };
        const word = for (words) |x| {
            if (std.mem.startsWith(u8, t[j..], x)) break x;
        } else break;
        j += word.len;
        var k = j;
        while (k < t.len and (std.ascii.isDigit(t[k]) or std.mem.indexOfScalar(u8, "IVXL", t[k]) != null)) k += 1;
        if (k == j) break;
        n = k;
        found = found or !std.mem.startsWith(u8, word, "cl");
    }
    return if (found) n else null;
}

fn authorities(arena: Allocator, style: Style, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    var all: std.ArrayList(Written) = .empty;
    try all.appendSlice(arena, &known);
    for (style.custom) |c| for (c.written) |form| try all.append(arena, .{ .kind = c.kind, .written = form, .code = c.written[0], .numbered = c.numbered });
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        if (i > 0 and t[i - 1] != ' ' and t[i - 1] != '(' and t[i - 1] != '"' and t[i - 1] != '[') continue;
        var best: ?Written = null;
        for (all.items) |form| {
            if (!std.mem.startsWith(u8, t[i..], form.written)) continue;
            const after = i + form.written.len;
            if (after < t.len and std.ascii.isAlphanumeric(t[after]) and std.ascii.isAlphanumeric(form.written[form.written.len - 1])) continue;
            if (best == null or form.written.len > best.?.written.len) best = form;
        }
        const form = best orelse continue;
        var after = i + form.written.len;
        if (!form.numbered) {
            const code = try std.fmt.allocPrint(arena, "{s}", .{form.code});
            try out.append(arena, .{ .at = i, .how = .full, .kind = form.kind, .key = code, .text = form.code });
            i = after - 1;
            continue;
        }
        if (form.form == .constitution) {
            const end = provisionAt(t, after) orelse continue;
            var key: std.ArrayList(u8) = .empty;
            try key.appendSlice(arena, form.code);
            for (t[after..end]) |c| if (c != ' ' and c != '.' and c != ',') try key.append(arena, std.ascii.toLower(c));
            try out.append(arena, .{ .at = i, .how = .full, .kind = form.kind, .key = key.items, .text = t[i..end] });
            i = end - 1;
            continue;
        }
        var title_from = i;
        if (form.titled) {
            if (i < 2 or t[i - 1] != ' ') continue;
            title_from = i - 1;
            while (title_from > 0 and std.ascii.isDigit(t[title_from - 1])) title_from -= 1;
            if (title_from == i - 1) continue;
        }
        const title = t[title_from..i];
        var number = skipSign(t, after);
        var prefix = t[title_from..number];
        // `MCL 750.81 and 750.82`, `§§ 1983, 1988`
        const several = std.mem.indexOf(u8, prefix, "\u{a7}\u{a7}") != null;
        var first = true;
        var dotted = false;
        while (numberAt(t, number)) |end| {
            const whole = partsAt(t, end);
            const base = t[number..end];
            if (first) dotted = std.mem.indexOfScalar(u8, base, '.') != null;
            const listed = if (style.subsections) t[number..whole] else base;
            if (several) {
                prefix = try std.mem.replaceOwned(u8, arena, prefix, "\u{a7}\u{a7}", "\u{a7}");
            }
            const text = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ prefix, if (std.mem.endsWith(u8, prefix, " ")) "" else " ", listed });
            try out.append(arena, .{ .at = if (first) title_from else number, .how = .full, .kind = form.kind, .key = try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ form.code, title, listed }), .text = text });
            first = false;
            after = whole;
            var next = whole;
            for ([_][]const u8{ ", and ", " and ", ", & ", " & ", ", " }) |join| if (std.mem.startsWith(u8, t[next..], join)) {
                next += join.len;
                break;
            };
            if (next == whole) break;
            const next_end = numberAt(t, next) orelse break;
            // Without `§§`, only a dotted number (750.82) after a dotted one is surely another section.
            if (!several and !(dotted and std.mem.indexOfScalar(u8, t[next..next_end], '.') != null)) break;
            if (reporterAt(style, t, next) != null) break;
            number = next;
        }
        if (!first) i = after - 1;
    }
    // `Id.` is the authority before it.
    var from: usize = 0;
    while (from < t.len) {
        const id = std.mem.indexOfPos(u8, t, from, "Id") orelse break;
        from = id + 2;
        if (id > 0 and std.ascii.isAlphanumeric(t[id - 1])) continue;
        const rest = t[from..];
        if (std.mem.startsWith(u8, rest, ".") or std.mem.startsWith(u8, rest, " at ")) try out.append(arena, .{ .at = id, .how = .again });
    }
}

// ---------------------------------------------------------------- books, articles and the like

/// Where the run of capitalized words ending at `end` begins (an author, or the name of a code or dictionary);
/// `end` when there is none.
fn authorStart(t: []const u8, end: usize) usize {
    var at = end;
    var start = end;
    var count: usize = 0;
    while (at > 0 and count < 10) : (count += 1) {
        const space = std.mem.lastIndexOfScalar(u8, t[0..at], ' ');
        const from = if (space) |s| s + 1 else 0;
        var word = t[from..at];
        const opened = word.len > 0 and (word[0] == '(' or word[0] == '"' or word[0] == '[');
        if (opened) word = word[1..];
        if (word.len == 0) break;
        const tail = word[word.len - 1];
        if (tail == ';' or tail == ':' or tail == ',' or tail == ')') break;
        const initial = word.len == 2 and std.ascii.isUpper(word[0]) and tail == '.';
        if (tail == '.' and !initial and !oneOf(word, &.{ "Jr.", "Sr.", "St.", "Co.", "Inc." })) break;
        if (oneOf(word, &signals)) break;
        const joins = oneOf(word, &.{ "&", "and", "of" });
        if (!std.ascii.isUpper(word[0]) and !joins) break;
        if (!joins) start = @intFromPtr(word.ptr) - @intFromPtr(t.ptr);
        if (opened) break;
        at = space orelse break;
    }
    return start;
}

/// Whether `text` reads as a title: its words are capitalized, but for the small ones.
fn titleLike(text: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    var count: usize = 0;
    while (words.next()) |word| : (count += 1) {
        if (std.ascii.isLower(word[0]) and !oneOf(word, &.{ "of", "and", "the", "on", "in", "a", "an", "for", "to", "or", "at", "by", "with", "from", "under", "v", "v." })) return false;
    }
    return count > 0;
}

/// The number after a `§` or `No` at `i`, and where it ends with its subsections.
fn sectionNumber(style: Style, t: []const u8, i: usize) ?struct { from: usize, end: usize, whole: usize } {
    const from = skipSign(t, i);
    const end = numberAt(t, from) orelse return null;
    const whole = partsAt(t, end);
    return .{ .from = from, .end = if (style.subsections) whole else end, .whole = whole };
}

fn addCite(arena: Allocator, out: *std.ArrayList(Found), at: usize, kind: []const u8, text: []const u8, name: []const u8) Allocator.Error!void {
    var key: std.ArrayList(u8) = .empty;
    for (text) |c| if (c != ' ' and c != ',' and c != '.') try key.append(arena, std.ascii.toLower(c));
    try out.append(arena, .{ .at = at, .how = .full, .kind = kind, .key = key.items, .text = text, .name = name });
}

fn secondary(arena: Allocator, style: Style, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    try restatements(arena, style, t, out);
    try attorneyGeneral(arena, t, out);
    try ordinances(arena, style, t, out);
    try dictionaries(arena, t, out);
    try articles(arena, t, out);
    try treatises(arena, style, t, out);
}

/// `Restatement (Second) of Torts, § 402A`.
fn restatements(arena: Allocator, style: Style, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, t, from, "Restatement")) |at| {
        from = at + 1;
        // One Restatement, not a heading about them.
        const next = t[at + "Restatement".len ..];
        for ([_][]const u8{ " (", " of ", " 2d", " 3d", " Second", " Third" }) |form| {
            if (std.mem.startsWith(u8, next, form)) break;
        } else continue;
        const sign = std.mem.indexOfPos(u8, t, at, "\u{a7}") orelse return;
        if (sign - at > 100 or std.mem.indexOf(u8, t[at..sign], "; ") != null) continue;
        const n = sectionNumber(style, t, sign) orelse continue;
        try addCite(arena, out, at, "other", t[at..n.end], "");
    }
}

/// `OAG, 2001, No 7000` and `Op Atty Gen No. 7000`.
fn attorneyGeneral(arena: Allocator, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    for ([_][]const u8{ "OAG", "Op Atty Gen", "Op. Atty. Gen.", "Op Att'y Gen", "Op. Att'y Gen.", "Op. Att\u{2019}y Gen.", "Op. Mich. Att'y Gen." }) |lead| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, t, from, lead)) |at| {
            from = at + lead.len;
            if (at > 0 and std.ascii.isAlphanumeric(t[at - 1])) continue;
            // Only years and punctuation stand before the number.
            var i = from;
            while (i < t.len and i - from < 40 and (std.ascii.isDigit(t[i]) or std.mem.indexOfScalar(u8, " ,-", t[i]) != null or std.mem.startsWith(u8, t[i..], "\u{2013}"))) i += if (t[i] < 0x80) 1 else 3;
            if (!std.mem.startsWith(u8, t[i..], "No")) continue;
            i += 2;
            while (i < t.len and (t[i] == '.' or t[i] == ' ')) i += 1;
            const end = numberAt(t, i) orelse continue;
            try addCite(arena, out, at, "other", t[at..end], "");
        }
    }
}

/// `Grand Rapids Code, § 1.5`, `Detroit Ordinance § 3-2-1`, `City of Troy Code of Ordinances, § 88.1`.
fn ordinances(arena: Allocator, style: Style, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    for ([_][]const u8{ "Code of Ordinances", "Code", "Ordinance", "Ordinances" }) |word| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, t, from, word)) |at| {
            from = at + word.len;
            if (at < 2 or t[at - 1] != ' ') continue;
            var i = from;
            if (i < t.len and t[i] == ',') i += 1;
            while (i < t.len and t[i] == ' ') i += 1;
            if (!std.mem.startsWith(u8, t[i..], "\u{a7}")) continue;
            const start = authorStart(t, at - 1);
            // `Code of Ordinances` is taken whole, not again at its last word.
            if (start == at - 1 or std.mem.endsWith(u8, t[0 .. at - 1], "Code of")) continue;
            const n = sectionNumber(style, t, i) orelse continue;
            try addCite(arena, out, start, "statutes", t[start..n.end], "");
        }
    }
}

/// `Black's Law Dictionary (11th ed)`.
fn dictionaries(arena: Allocator, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, t, from, "Dictionary")) |at| {
        from = at + "Dictionary".len;
        if (at < 2 or t[at - 1] != ' ') continue;
        const start = authorStart(t, at - 1);
        if (start == at - 1) continue;
        var end = from;
        if (std.mem.startsWith(u8, t[end..], " of ")) {
            var i = end + 4;
            while (i < t.len) {
                const stop = std.mem.indexOfAnyPos(u8, t, i, " ,.;:()") orelse t.len;
                const word = t[i..stop];
                if (word.len == 0 or !titleLike(word)) break;
                if (std.ascii.isUpper(word[0])) end = stop;
                if (stop >= t.len or t[stop] != ' ') break;
                i = stop + 1;
            }
        }
        const text = t[start..end];
        if (std.mem.startsWith(u8, t[end..], " (")) if (std.mem.indexOfScalarPos(u8, t, end, ')')) |close| {
            if (close - end <= 40) end = close + 1;
        };
        // One book however its edition is written the next time.
        try addCite(arena, out, start, "other", text, "");
        out.items[out.items.len - 1].text = t[start..end];
    }
}

/// `Writer, Invented Title, 100 Mich L Rev 5 (2001)`.
fn articles(arena: Allocator, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    for ([_][]const u8{ " L Rev ", " L. Rev. ", " Law Review ", " LJ ", " L J ", " L.J. ", " BJ ", " B.J. ", " Bar J ", " Bar Journal " }) |journal| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, t, from, journal)) |at| {
            from = at + 1;
            const page = at + journal.len;
            var end = page;
            while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
            if (end == page) continue;
            // Back over the journal's name to its volume.
            var i = at;
            var words: usize = 0;
            const volume = while (words < 7) : (words += 1) {
                const space = std.mem.lastIndexOfScalar(u8, t[0..i], ' ');
                const first = if (space) |s| s + 1 else 0;
                const word = t[first..i];
                if (word.len == 0) break null;
                if (std.ascii.isDigit(word[0])) {
                    for (word) |c| {
                        if (!std.ascii.isDigit(c)) break;
                    } else break first;
                    break null;
                }
                i = space orelse break null;
            } else null;
            var start = volume orelse continue;
            var name: []const u8 = "";
            if (start >= 2 and std.mem.eql(u8, t[start - 2 .. start], ", ")) {
                // The title may have commas of its own, so try a few back.
                var before = start - 2;
                for (0..3) |_| {
                    const comma = std.mem.lastIndexOf(u8, t[0..before], ", ") orelse break;
                    before = comma;
                    const title = t[comma + 2 .. start - 2];
                    if (title.len > 200 or title.len == 0) break;
                    const author = authorStart(t, comma);
                    if (author >= comma or std.ascii.isLower(title[0]) or !titleLike(title)) continue;
                    // `A Selective, Annotated Bibliography`: that is the title's beginning, not who wrote it.
                    for ([_][]const u8{ "A ", "An ", "The ", "On " }) |article| {
                        if (std.mem.startsWith(u8, t[author..comma], article)) break;
                    } else {
                        name = t[author..comma];
                        start = author;
                        break;
                    }
                }
            }
            const year = yearAt(t, end);
            try addCite(arena, out, start, "other", t[start..end], name);
            if (year) |y| out.items[out.items.len - 1].text = try std.fmt.allocPrint(arena, "{s} {s}", .{ t[start..end], y });
        }
    }
}

/// A book cited by section or edition: `2 Longhofer, Michigan Court Rules Practice, § 2116.1` or
/// `Writer, Invented Treatise (2d ed)`. A volume or an edition is wanted, or prose would be taken for a book.
fn treatises(arena: Allocator, style: Style, t: []const u8, out: *std.ArrayList(Found)) Allocator.Error!void {
    // By section.
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, t, from, "\u{a7}")) |sign| {
        from = sign + "\u{a7}".len;
        const n = sectionNumber(style, t, sign) orelse continue;
        var title_end = sign;
        while (title_end > 0 and (t[title_end - 1] == ' ' or t[title_end - 1] == ',')) title_end -= 1;
        var edition = false;
        if (title_end > 0 and t[title_end - 1] == ')') {
            const open = std.mem.lastIndexOfScalar(u8, t[0..title_end], '(') orelse continue;
            if (std.mem.indexOf(u8, t[open..title_end], "ed") == null or open == 0) continue;
            edition = true;
            title_end = open - 1;
        }
        try book(arena, out, t, title_end, n.end, edition);
    }
    // By edition alone.
    from = 0;
    while (std.mem.indexOfScalarPos(u8, t, from, '(')) |open| {
        from = open + 1;
        const close = std.mem.indexOfScalarPos(u8, t, open, ')') orelse break;
        if (close - open > 40 or open == 0) continue;
        const inside = t[open + 1 .. close];
        if (std.mem.indexOf(u8, inside, " ed") == null or !std.ascii.isDigit(inside[0])) continue;
        const after = std.mem.trimStart(u8, t[close + 1 ..], ", ");
        if (std.mem.startsWith(u8, after, "\u{a7}")) continue;
        try book(arena, out, t, open - 1, close + 1, true);
    }
}

fn book(arena: Allocator, out: *std.ArrayList(Found), t: []const u8, title_end: usize, end: usize, edition: bool) Allocator.Error!void {
    const comma = std.mem.lastIndexOf(u8, t[0..title_end], ", ") orelse return;
    const title = t[comma + 2 .. title_end];
    if (title.len < 4 or title.len > 150 or !titleLike(title)) return;
    // Another citation or sentence would be inside it.
    if (std.mem.indexOfAny(u8, title, ";\"") != null or std.mem.indexOf(u8, title, "\u{201c}") != null) return;
    // These have finders of their own.
    for ([_][]const u8{ "Dictionary", "Restatement" }) |w_| if (std.mem.indexOf(u8, title, w_) != null) return;
    var start = authorStart(t, comma);
    if (start >= comma) return;
    const name = t[start..comma];
    var volume = false;
    if (start >= 2 and t[start - 1] == ' ') {
        var i = start - 1;
        while (i > 0 and std.ascii.isDigit(t[i - 1])) i -= 1;
        if (i < start - 1 and start - 1 - i <= 3 and (i == 0 or t[i - 1] == ' ' or t[i - 1] == '(')) {
            start = i;
            volume = true;
        }
    }
    if (!volume and !edition) return;
    try addCite(arena, out, start, "other", t[start..end], name);
}

// ---------------------------------------------------------------- the table

pub const Entry = struct {
    /// Index into the style's sections.
    section: usize,
    /// cases, constitutions, statutes, rules, regulations, other or exhibits.
    kind: []const u8 = "",
    text: []const u8,
    /// The pages it is on, rising.
    pages: []const u32,
};

/// The draft's words with their spacing made even, and where each page begins.
const Flat = struct {
    text: []const u8,
    starts: []const usize,

    fn pageOf(self: Flat, at: usize) usize {
        var n: usize = 0;
        while (n + 1 < self.starts.len and self.starts[n + 1] <= at) n += 1;
        return n;
    }
};

/// A page without the page number printed alone at its foot or head, which would break a citation running over.
fn body(page: []const u8) []const u8 {
    var text = std.mem.trim(u8, page, " \t\r\n");
    if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| if (pageMark(text[nl + 1 ..])) {
        text = std.mem.trimEnd(u8, text[0..nl], " \t\r\n");
    };
    return text;
}

fn pageMark(line: []const u8) bool {
    const l = std.mem.trim(u8, line, " \t\r-");
    if (l.len == 0 or l.len > 5) return false;
    for (l) |c| if (!std.ascii.isDigit(c) and std.mem.indexOfScalar(u8, "ivxl", c) == null) return false;
    return true;
}

fn flatten(arena: Allocator, pages: []const []const u8) Allocator.Error!Flat {
    var out: std.ArrayList(u8) = .empty;
    const starts = try arena.alloc(usize, pages.len);
    for (pages, starts) |page, *start| {
        start.* = out.items.len;
        var space = false;
        for (body(page)) |c| {
            if (c == ' ' or c == '\n' or c == '\r' or c == '\t') {
                space = true;
                continue;
            }
            if (space and out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
            space = false;
            try out.append(arena, c);
        }
        if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
    }
    return .{ .text = out.items, .starts = starts };
}

fn lastWord(name: []const u8) []const u8 {
    return name[if (std.mem.lastIndexOfScalar(u8, name, ' ')) |space| space + 1 else 0..];
}

fn lessFound(_: void, a: Found, b: Found) bool {
    return a.at < b.at;
}

/// Alphabetical, numbers by their value: `750.9` before `750.81` is wrong only to a lawyer, so sections are compared
/// part by part.
fn order(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            var x = i;
            var y = j;
            while (x < a.len and std.ascii.isDigit(a[x])) x += 1;
            while (y < b.len and std.ascii.isDigit(b[y])) y += 1;
            const one = std.mem.trimStart(u8, a[i..x], "0");
            const two = std.mem.trimStart(u8, b[j..y], "0");
            if (one.len != two.len) return std.math.order(one.len, two.len);
            const by_digits = std.mem.order(u8, one, two);
            if (by_digits != .eq) return by_digits;
            i = x;
            j = y;
            continue;
        }
        const by_letter = std.math.order(std.ascii.toLower(a[i]), std.ascii.toLower(b[j]));
        if (by_letter != .eq) return by_letter;
        i += 1;
        j += 1;
    }
    return std.math.order(a.len - i, b.len - j);
}

fn lessEntry(_: void, a: Entry, b: Entry) bool {
    if (a.section != b.section) return a.section < b.section;
    return order(a.text, b.text) == .lt;
}

fn sectionOf(style: Style, kind: []const u8) usize {
    for (style.sections, 0..) |s, i| for (s.holds) |k| if (std.mem.eql(u8, k, kind)) return i;
    // A kind no section holds goes in the last.
    return style.sections.len -| 1;
}

/// One place an authority is cited: a byte of the text searched, and which entry it is.
pub const Occurrence = struct { at: usize, entry: usize };

pub const Gathered = struct {
    /// In the order of the table, without pages.
    entries: []const Entry,
    /// In the order of the text.
    occurrences: []const Occurrence,
};

/// Every authority cited in `text` (spacing already even) and every place each is cited.
pub fn gather(arena: Allocator, style: Style, text: []const u8) Allocator.Error!Gathered {
    var found: std.ArrayList(Found) = .empty;
    try cases(arena, style, text, &found);
    try authorities(arena, style, text, &found);
    try secondary(arena, style, text, &found);
    std.mem.sort(Found, found.items, {}, lessFound);

    var list: std.ArrayList(Found) = .empty;
    var keys: std.StringHashMapUnmanaged(usize) = .empty;
    // Full citations first, so that a short form before the full one (an introduction) is still placed.
    for (found.items) |f| {
        if (f.how != .full) continue;
        const key = try std.fmt.allocPrint(arena, "{s}|{s}", .{ f.kind, f.key });
        const slot = try keys.getOrPut(arena, key);
        if (!slot.found_existing) {
            slot.value_ptr.* = list.items.len;
            try list.append(arena, f);
        } else {
            // A later citation may be the one that gives the name and year.
            const have = &list.items[slot.value_ptr.*];
            if (have.name.len == 0 and f.name.len > 0) have.* = f;
        }
    }
    var places: std.ArrayList(Occurrence) = .empty;
    var last: ?usize = null;
    for (found.items) |f| {
        const entry: ?usize = switch (f.how) {
            .full => keys.get(try std.fmt.allocPrint(arena, "{s}|{s}", .{ f.kind, f.key })),
            .again => last,
            .short => short: {
                // The same volume and reporter, and by the name when two cases share those.
                var by_volume: ?usize = null;
                for (list.items, 0..) |b, n| {
                    if (!std.mem.eql(u8, b.kind, "cases")) continue;
                    const same_volume = f.key.len > 0 and b.key.len > f.key.len and b.key[f.key.len] == ' ' and std.mem.startsWith(u8, b.key, f.key);
                    const same_name = f.name.len > 0 and std.mem.indexOf(u8, b.name, lastWord(f.name)) != null;
                    if (same_name and (same_volume or f.key.len == 0)) break :short n;
                    if (same_volume and by_volume == null) by_volume = n;
                }
                // `Writer, supra` may be an article or a treatise, by its author.
                if (by_volume == null and f.key.len == 0 and f.name.len > 0) for (list.items, 0..) |b, n| {
                    if (std.mem.eql(u8, b.kind, "other") and b.name.len > 0 and std.mem.eql(u8, lastWord(b.name), lastWord(f.name))) break :short n;
                };
                break :short by_volume;
            },
        };
        const n = entry orelse continue;
        last = n;
        try places.append(arena, .{ .at = f.at, .entry = n });
    }
    // Into the order of the table.
    const Sorting = struct { entry: Entry, was: usize };
    const sorted = try arena.alloc(Sorting, list.items.len);
    for (list.items, sorted, 0..) |f, *o, n| o.* = .{ .entry = .{ .section = sectionOf(style, f.kind), .kind = f.kind, .text = f.text, .pages = &.{} }, .was = n };
    std.mem.sort(Sorting, sorted, {}, struct {
        fn less(_: void, a: Sorting, b: Sorting) bool {
            return lessEntry({}, a.entry, b.entry);
        }
    }.less);
    const entries = try arena.alloc(Entry, sorted.len);
    const now = try arena.alloc(usize, sorted.len);
    for (sorted, entries, 0..) |o, *e, n| {
        e.* = o.entry;
        now[o.was] = n;
    }
    for (places.items) |*o| o.entry = now[o.entry];
    return .{ .entries = entries, .occurrences = places.items };
}

/// The authorities cited in `pages` (one string a sheet). Sheets before `first` (1 is the first sheet) are the cover
/// and tables: they are not read, and `first` is page 1.
pub fn table(arena: Allocator, style: Style, pages: []const []const u8, first: usize) Allocator.Error![]const Entry {
    const skip = @min(pages.len, first -| 1);
    const flat = try flatten(arena, pages[skip..]);
    const got = try gather(arena, style, flat.text);
    const lists = try arena.alloc(std.ArrayList(u32), got.entries.len);
    @memset(lists, .empty);
    for (got.occurrences) |o| {
        const page: u32 = @intCast(flat.pageOf(o.at) + 1);
        if (std.mem.indexOfScalar(u32, lists[o.entry].items, page) == null) try lists[o.entry].append(arena, page);
    }
    const out = try arena.dupe(Entry, got.entries);
    for (out, lists) |*e, l| {
        std.mem.sort(u32, l.items, {}, std.sort.asc(u32));
        e.pages = l.items;
    }
    return out;
}

/// The pages as the table writes them: `1, 3-5` or `passim`.
pub fn pageList(arena: Allocator, style: Style, pages: []const u32) Allocator.Error![]const u8 {
    if (style.passim > 0 and pages.len >= style.passim) return "passim";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < pages.len) {
        var j = i;
        if (style.ranges) while (j + 1 < pages.len and pages[j + 1] == pages[j] + 1) : (j += 1) {};
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        if (j > i + 1) {
            try out.print(arena, "{d}-{d}", .{ pages[i], pages[j] });
            i = j + 1;
        } else {
            try out.print(arena, "{d}", .{pages[i]});
            i += 1;
        }
    }
    return out.items;
}

// ---------------------------------------------------------------- the Word file

pub const Row = struct { section: usize, text: []const u8, pages: []const u8 };

fn xmlText(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        0...0x1f => try out.append(arena, ' '),
        else => try out.append(arena, c),
    };
}

fn run(arena: Allocator, out: *std.ArrayList(u8), properties: []const u8, text: []const u8) Allocator.Error!void {
    try out.print(arena, "<w:r><w:rPr>{s}</w:rPr><w:t xml:space=\"preserve\">", .{properties});
    try xmlText(arena, out, text);
    try out.appendSlice(arena, "</w:t></w:r>");
}

/// How much of a case's entry is its name: up to the comma before its first number.
pub fn nameLength(text: []const u8) usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, ", ")) |at| {
        const rest = text[at + 2 ..];
        if (rest.len > 0 and (std.ascii.isDigit(rest[0]) or rest[0] == '_') or std.mem.startsWith(u8, rest, "unpublished")) return at;
        from = at + 2;
    }
    return 0;
}

/// The table as a Word document: each section under its heading, the pages at the right after a row of dots.
pub fn docx(arena: Allocator, style: Style, rows: []const Row) Allocator.Error![]const u8 {
    var d: std.ArrayList(u8) = .empty;
    try d.appendSlice(arena, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>");
    try d.appendSlice(arena, "<w:p><w:pPr><w:spacing w:after=\"240\"/><w:jc w:val=\"center\"/></w:pPr>");
    try run(arena, &d, "<w:b/>", style.heading);
    try d.appendSlice(arena, "</w:p>");
    for (style.sections, 0..) |section, n| {
        var headed = false;
        for (rows) |row| {
            if (row.section != n) continue;
            if (!headed) {
                try d.appendSlice(arena, "<w:p><w:pPr><w:keepNext/><w:spacing w:before=\"240\" w:after=\"120\"/></w:pPr>");
                try run(arena, &d, "<w:b/>", section.title);
                try d.appendSlice(arena, "</w:p>");
                headed = true;
            }
            // The text wraps short of the column of page numbers, its later lines indented.
            try d.appendSlice(arena, "<w:p><w:pPr><w:tabs><w:tab w:val=\"right\" w:leader=\"dot\" w:pos=\"9350\"/></w:tabs><w:spacing w:after=\"120\"/><w:ind w:left=\"720\" w:right=\"1440\" w:hanging=\"720\"/></w:pPr>");
            var is_cases = false;
            for (section.holds) |k| is_cases = is_cases or std.mem.eql(u8, k, "cases");
            const name = if (is_cases and style.case_names != .plain) nameLength(row.text) else 0;
            if (name > 0) try run(arena, &d, if (style.case_names == .italic) "<w:i/>" else "<w:u w:val=\"single\"/>", row.text[0..name]);
            try run(arena, &d, "", row.text[name..]);
            try d.appendSlice(arena, "<w:r><w:tab/></w:r>");
            try run(arena, &d, if (std.mem.eql(u8, row.pages, "passim")) "<w:i/>" else "", row.pages);
            try d.appendSlice(arena, "</w:p>");
        }
    }
    try d.appendSlice(arena, "<w:sectPr><w:pgSz w:w=\"12240\" w:h=\"15840\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\"/></w:sectPr></w:body></w:document>");
    return @import("ziparchive.zig").storedZip(arena, &.{
        .{ "[Content_Types].xml", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/></Types>" },
        .{ "_rels/.rels", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/></Relationships>" },
        .{ "word/document.xml", d.items },
    });
}

// ---------------------------------------------------------------- a person's own styles

/// Styles are kept beside a person's projects, one TOML file each.
const styles_dir = "styles";
const max_styles = 50;
pub const max_style_bytes = 16 * 1024;

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 40 or name[0] == ' ' or name[0] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != ' ' and c != '-' and c != '_') return false;
    return true;
}

fn stylePath(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}.toml", .{ dir, styles_dir, name });
}

pub fn listStyles(arena: Allocator, io: std.Io, dir: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var d = std.Io.Dir.cwd().openDir(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, styles_dir }), .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
        const name = entry.name[0 .. entry.name.len - ".toml".len];
        if (validName(name) and out.items.len < max_styles) try out.append(arena, try arena.dupe(u8, name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return order(a, b) == .lt;
        }
    }.less);
    return out.items;
}

/// The text of the style `id`: a built-in's name, or `own:` and the name of a saved one.
pub fn styleText(arena: Allocator, io: std.Io, dir: []const u8, id: []const u8) Allocator.Error!?[]const u8 {
    if (builtin(id)) |b| return b.text;
    if (!std.mem.startsWith(u8, id, "own:") or !validName(id[4..])) return null;
    return std.Io.Dir.cwd().readFileAlloc(io, try stylePath(arena, dir, id[4..]), arena, .limited(max_style_bytes)) catch |e| {
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    };
}

pub fn saveStyle(arena: Allocator, io: std.Io, dir: []const u8, name: []const u8, text: []const u8) error{ OutOfMemory, BadName, TooMany, Io }!void {
    if (!validName(name)) return error.BadName;
    if (text.len > max_style_bytes) return error.TooMany;
    const have = try listStyles(arena, io, dir);
    const replaces = for (have) |h| {
        if (std.mem.eql(u8, h, name)) break true;
    } else false;
    if (!replaces and have.len >= max_styles) return error.TooMany;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, styles_dir })) catch return error.Io;
    const f = cwd.createFile(io, try stylePath(arena, dir, name), .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
    defer f.close(io);
    f.writePositionalAll(io, text, 0) catch return error.Io;
}

pub fn deleteStyle(arena: Allocator, io: std.Io, dir: []const u8, name: []const u8) Allocator.Error!bool {
    if (!validName(name)) return false;
    std.Io.Dir.cwd().deleteFile(io, try stylePath(arena, dir, name)) catch return false;
    return true;
}

// ---------------------------------------------------------------- the draft

pub const PdfError = error{ OutOfMemory, Io, Unreadable };

/// The pages of a PDF, by `pdftotext` (poppler-utils). The file is written to `dir` for it and removed after.
pub fn pdfPages(arena: Allocator, io: std.Io, dir: []const u8, data: []const u8) PdfError![]const []const u8 {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return error.Io;
    var fresh: [8]u8 = undefined;
    io.randomSecure(&fresh) catch return error.Io;
    const path = try std.fmt.allocPrint(arena, "{s}/draft-{s}.tmp", .{ dir, &std.fmt.bytesToHex(fresh, .lower) });
    {
        const f = cwd.createFile(io, path, .{ .exclusive = true, .permissions = std.Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
        defer f.close(io);
        f.writePositionalAll(io, data, 0) catch return error.Io;
    }
    defer cwd.deleteFile(io, path) catch {};
    const r = std.process.run(arena, io, .{
        .argv = &.{ "pdftotext", "-enc", "UTF-8", "-q", path, "-" },
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
    if (!r.term.success() or !std.unicode.utf8ValidateSlice(r.stdout)) return error.Unreadable;
    return splitPages(arena, r.stdout);
}

/// `pdftotext` ends every page with a form feed.
fn splitPages(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\x0c"), '\x0c');
    while (it.next()) |page| try out.append(arena, page);
    return out.items;
}

// ---------------------------------------------------------------- the table, to be looked over

/// The entries as lines a person can change: `# Section`, then `entry | pages`.
pub fn draftText(arena: Allocator, style: Style, entries: []const Entry) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var section: ?usize = null;
    for (entries) |e| {
        if (section != e.section) {
            if (section != null) try out.append(arena, '\n');
            section = e.section;
            try out.print(arena, "# {s}\n", .{style.sections[e.section].title});
        }
        try out.print(arena, "{s} | {s}\n", .{ e.text, try pageList(arena, style, e.pages) });
    }
    return out.items;
}

/// `draftText` as changed by the person. `bad_line` is set when a line cannot be placed.
pub fn rowsOf(arena: Allocator, style: Style, text: []const u8, bad_line: *[]const u8) error{ OutOfMemory, BadLine }![]const Row {
    var out: std.ArrayList(Row) = .empty;
    var section: ?usize = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# ")) {
            section = for (style.sections, 0..) |s, n| {
                if (std.ascii.eqlIgnoreCase(s.title, line[2..])) break n;
            } else null;
            if (section != null) continue;
        } else if (section) |n| {
            const bar = std.mem.lastIndexOfScalar(u8, line, '|');
            const entry = std.mem.trim(u8, if (bar) |b| line[0..b] else line, " ");
            const pages = if (bar) |b| std.mem.trim(u8, line[b + 1 ..], " ") else "";
            try out.append(arena, .{ .section = n, .text = entry, .pages = pages });
            continue;
        }
        bad_line.* = line;
        return error.BadLine;
    }
    return out.items;
}

const testing = std.testing;

fn expectEntry(a: Allocator, style: Style, got: []const Entry, section: []const u8, text: []const u8, pages: []const u8) !void {
    for (got) |e| {
        if (!std.mem.eql(u8, e.text, text)) continue;
        try testing.expectEqualStrings(section, style.sections[e.section].title);
        try testing.expectEqualStrings(pages, try pageList(a, style, e.pages));
        return;
    }
    for (got) |e| std.debug.print("have: {s}\n", .{e.text});
    std.debug.print("wanted: {s}\n", .{text});
    return error.TestExpectedEqual;
}

test "names are read back to where they begin, no further" {
    const cases_ = [_][2][]const u8{
        .{ "5-6 In re LT, ", "In re LT" },
        .{ "Fifth Edition Section 1.2 Dougherty, ", "Dougherty" },
        .{ "MCL 600.1721.4 See In re Jacques, ", "In re Jacques" },
        .{ "Smith (1998). AFL-CIO v Civil Service Comm (On Remand), ", "AFL-CIO v Civil Service Comm (On Remand)" },
        .{ "Mich 1 (1998) Ass'n (AFL-CIO), ", "Ass'n (AFL-CIO)" },
    };
    for (cases_) |c| {
        const end = c[0].len - 2;
        try testing.expectEqualStrings(c[1], c[0][nameStart(c[0], end).?..end]);
    }
}

test "a public act is a statute, not a Pennsylvania case" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const style = try parseStyle(a, builtins[0].text, &why);
    const got = try table(a, style, &.{"As amended by 1974 PA 150."}, 1);
    try testing.expectEqual(@as(usize, 1), got.len);
    try expectEntry(a, style, got, "Statutes", "1974 PA 150", "1");
}

test "the built-in styles can be read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    for (builtins) |b| _ = try parseStyle(a, b.text, &why);
    try testing.expectError(error.BadStyle, parseStyle(a, "heading = \"X\"", &why));
    try testing.expectError(error.BadStyle, parseStyle(a, "pasim = 3", &why));
    try testing.expect(std.mem.indexOf(u8, why, "pasim") != null);
}

test "a Michigan brief: names, short forms, Id., statutes and rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const style = try parseStyle(a, builtins[0].text, &why);
    const pages = [_][]const u8{
        "Cover page citing MCL 1.1",
        "The standard is settled. People v Smith, 459 Mich 23, 27; 586 NW2d 1 (1998). See also\nMCL 750.81(2) and 750.82; MCR 2.116(C)(10).\n\n1",
        "In re Sanders, 495 Mich 394 (2014), and Const 1963, art 1, § 17 apply. Under US\nConst, Am XIV, the rule in MRE 401 is\n\n2",
        "The court in Smith, 459 Mich at 30, held so. Id. at 31. MCL 750.81. People v Doe, unpublished per curiam opinion of the Court of Appeals (Docket No. 123456).\n3",
    };
    const got = try table(a, style, &pages, 2);
    try expectEntry(a, style, got, "Cases", "People v Smith, 459 Mich 23; 586 NW2d 1 (1998)", "1, 3");
    try expectEntry(a, style, got, "Cases", "In re Sanders, 495 Mich 394 (2014)", "2");
    try expectEntry(a, style, got, "Cases", "People v Doe, unpublished per curiam opinion of the Court of Appeals (Docket No. 123456)", "3");
    try expectEntry(a, style, got, "Statutes", "MCL 750.81", "1, 3");
    try expectEntry(a, style, got, "Statutes", "MCL 750.82", "1");
    try expectEntry(a, style, got, "Court Rules", "MCR 2.116", "1");
    try expectEntry(a, style, got, "Court Rules", "MRE 401", "2");
    try testing.expect(nameStart("Exhibit A. People v John A. Doe, ", 31).? == 11);
    try expectEntry(a, style, got, "Constitutional Provisions", "Const 1963, art 1, § 17", "2");
    try expectEntry(a, style, got, "Constitutional Provisions", "US Const, Am XIV", "2");
    try testing.expectEqual(@as(usize, 9), got.len);
}

test "Indigo forms, a style's own authorities, ranges and passim" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const own = try std.mem.concat(a, u8, &.{ builtins[1].text,
        \\[[authority]]
        \\kind = "other"
        \\written = ["Black's Law Dictionary"]
        \\numbered = false
        \\[[authority]]
        \\kind = "other"
        \\written = ["Exhibit"]
        \\
    });
    const style = try parseStyle(a, own, &why);
    const one = "See Brown v. Board of Education, 347 U.S. 483, 495 (1954); Seltzer v. Green Day, Inc., 725 F.3d 1170 (9th Cir. 2013); 42 U.S.C. §§ 1983, 1988; 36 C.F.R. § 272.1; Fed. R. Civ. P. 12(b)(6); U.S. Const. amend. XIV, § 1; Black's Law Dictionary; Exhibit A.";
    const pages = [_][]const u8{ one, "Brown, 347 U.S. at 494.", "Id.", "Brown, supra.", "", "Id. 42 U.S.C. § 1983." };
    const got = try table(a, style, &pages, 1);
    try expectEntry(a, style, got, "Cases", "Brown v. Board of Education, 347 U.S. 483 (1954)", "1-4, 6");
    try expectEntry(a, style, got, "Cases", "Seltzer v. Green Day, Inc., 725 F.3d 1170 (9th Cir. 2013)", "1");
    try expectEntry(a, style, got, "Statutes", "42 U.S.C. § 1983", "1, 6");
    try expectEntry(a, style, got, "Statutes", "42 U.S.C. § 1988", "1");
    try expectEntry(a, style, got, "Regulations", "36 C.F.R. § 272.1", "1");
    try expectEntry(a, style, got, "Rules", "Fed. R. Civ. P. 12", "1");
    try expectEntry(a, style, got, "Constitutional Provisions", "U.S. Const. amend. XIV, § 1", "1");
    try expectEntry(a, style, got, "Other Authorities", "Black's Law Dictionary", "1");
    try expectEntry(a, style, got, "Other Authorities", "Exhibit A", "1");
    try testing.expectEqualStrings("passim", try pageList(a, style, &.{ 1, 2, 3, 4, 5, 6 }));
}

test "the Word file holds the table, names set apart" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const style = try parseStyle(a, builtins[0].text, &why);
    const file = try docx(a, style, &.{.{ .section = 0, .text = "People v Smith & Co, 459 Mich 23 (1998)", .pages = "1, 3" }});
    try testing.expect(std.mem.startsWith(u8, file, "PK"));
    try testing.expect(std.mem.indexOf(u8, file, "<w:i/></w:rPr><w:t xml:space=\"preserve\">People v Smith &amp; Co</w:t>") != null);
    try testing.expect(std.mem.indexOf(u8, file, "INDEX OF AUTHORITIES") != null);
    try testing.expect(std.mem.indexOf(u8, file, "Statutes") == null);
}

test "the table as lines, changed and read back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const style = try parseStyle(a, builtins[0].text, &why);
    const got = try table(a, style, try splitPages(a, "MCL 600.1\x0cMCL 600.1 and MCR 2.116\x0c"), 1);
    const text = try draftText(a, style, got);
    try testing.expectEqualStrings("# Statutes\nMCL 600.1 | 1, 2\n\n# Court Rules\nMCR 2.116 | 2\n", text);
    const rows = try rowsOf(a, style, text, &why);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("1, 2", rows[0].pages);
    try testing.expectError(error.BadLine, rowsOf(a, style, "MCL 1.1 | 2", &why));
    try testing.expectError(error.BadLine, rowsOf(a, style, "# Nowhere\nMCL 1.1 | 2", &why));
}

test "a person's styles are kept by name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expectError(error.BadName, saveStyle(a, testing.io, dir, "../x", "a"));
    try saveStyle(a, testing.io, dir, "My court", builtins[0].text);
    try testing.expectEqualStrings("My court", (try listStyles(a, testing.io, dir))[0]);
    try testing.expectEqualStrings(builtins[0].text, (try styleText(a, testing.io, dir, "own:My court")).?);
    try testing.expect(try styleText(a, testing.io, dir, "own:../../etc") == null);
    try testing.expect(try deleteStyle(a, testing.io, dir, "My court"));
    try testing.expectEqual(@as(usize, 0), (try listStyles(a, testing.io, dir)).len);
}

test "the early federal reporters are read, and the words How and Wall alone are not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const style = try parseStyle(a, builtins[1].text, &why);
    const got = try table(a, style, &.{"Ash v. Elm, 6 F. Cas. 546 (1823); Oak v. Fir, 7 How. 283 (1849). See chapter 5 How 3 and 2 Wall 4."}, 1);
    var early: usize = 0;
    for (got) |e| {
        try testing.expect(std.mem.indexOf(u8, e.text, "How 3") == null and std.mem.indexOf(u8, e.text, "Wall 4") == null);
        if (std.mem.indexOf(u8, e.text, "F. Cas. 546") != null or std.mem.indexOf(u8, e.text, "How. 283") != null) early += 1;
    }
    try testing.expectEqual(@as(usize, 2), early);
}

test "books, articles, instructions, opinions and ordinances are found, and prose is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const style = try parseStyle(a, builtin("michigan").?.text, &why);
    const wanted = [_][]const u8{
        "M Civ JI 10.02",
        "M Crim JI 7.15",
        "Restatement (Second) of Torts, \u{a7} 402A",
        "2 Longhofer, Michigan Court Rules Practice, \u{a7} 2116.1",
        "Writer, Invented Treatise on Nothing (2d ed)",
        "John A. Writer, An Invented Title, 100 Mich L Rev 5 (2001)",
        "Black's Law Dictionary (11th ed)",
        "OAG, 2001, No 7000",
        "Grand Rapids Code, \u{a7} 1.5",
        "City of Troy Code of Ordinances, \u{a7} 88.1",
    };
    for (wanted) |cite| {
        const got = try gather(a, style, try std.fmt.allocPrint(a, "The point is settled. See {s}.", .{cite}));
        errdefer std.debug.print("{s}: {d} entries, first {s}\n", .{ cite, got.entries.len, if (got.entries.len > 0) got.entries[0].text else "" });
        try std.testing.expectEqual(@as(usize, 1), got.entries.len);
        try std.testing.expectEqualStrings(cite, got.entries[0].text);
    }
    const commas = try gather(a, style, "See Jane Writer, A Short, Invented Survey, 39 Val U L Rev 393.");
    try std.testing.expectEqualStrings("Jane Writer, A Short, Invented Survey, 39 Val U L Rev 393", commas.entries[0].text);
    // Said again by its author.
    const again = try gather(a, style, "See John A. Writer, An Invented Title, 100 Mich L Rev 5 (2001). Writer, supra. Id. at 7.");
    try std.testing.expectEqual(@as(usize, 1), again.entries.len);
    try std.testing.expectEqual(@as(usize, 3), again.occurrences.len);
    const none = try gather(a, style, "Restatements, Periodicals, and Other Secondary Sources | 87 | | \u{a7} 3:1. In 2019, the plaintiff moved. On page 3 Defendant cites the Act, \u{a7} 5. The Dictionary says so, and the code is silent.");
    try std.testing.expectEqual(@as(usize, 0), none.entries.len);
}
