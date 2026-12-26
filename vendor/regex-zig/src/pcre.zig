// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Parser for the `.pcre` dialect: the pattern syntax of PCRE2 as documented in
//! pcre2pattern(3), release 10.46. It shares the character-class machinery of
//! parse.zig and produces the same AST. Where the behaviour differs from
//! PCRE2 is in docs/compatibility/pcre.md.

const std = @import("std");
const ast = @import("ast.zig");
const parse = @import("parse.zig");
const ucp = @import("utf8.zig");
const unicode = @import("unicode.zig");
const more = @import("pcre_unicode.zig");

const Node = ast.Node;
const Parser = parse.Parser;
const Class = Parser.Class;
const Error = parse.Error;

const Newline = enum { lf, cr, crlf, anycrlf, any, nul };

/// Quantifiable or not. An unlimited repeat of a look-around is cut to one
/// more than its minimum.
const Kind = enum { item, look, none };

const Atom = struct { node: *const Node, kind: Kind = .item };

/// A reference that can only be resolved once every group has been seen.
const Fixup = struct {
    node: *Node,
    /// The group by number, or when `name` is set the groups of that name.
    number: u32 = 0,
    name: []const u8 = "",
    pos: usize,
    what: enum {
        backref,
        call,
        /// `(?(2)` and `(?(<name>)`.
        cond,
        /// `(?(R&name)`.
        cond_recursion,
        /// `(?(name)`, which `R` and `R2` also look like.
        cond_bare,
        /// One entry of the list of `(*scs:(...)`.
        scan,
    },
    /// For `.scan`: where the group numbers go.
    list: ?*std.ArrayList(u32) = null,
};

const horizontal = [_]ucp.CpRange{
    .{ .lo = 0x09, .hi = 0x09 },     .{ .lo = 0x20, .hi = 0x20 },     .{ .lo = 0xA0, .hi = 0xA0 },
    .{ .lo = 0x1680, .hi = 0x1680 }, .{ .lo = 0x180E, .hi = 0x180E }, .{ .lo = 0x2000, .hi = 0x200A },
    .{ .lo = 0x202F, .hi = 0x202F }, .{ .lo = 0x205F, .hi = 0x205F }, .{ .lo = 0x3000, .hi = 0x3000 },
};
const vertical = [_]ucp.CpRange{
    .{ .lo = 0x0A, .hi = 0x0D }, .{ .lo = 0x85, .hi = 0x85 }, .{ .lo = 0x2028, .hi = 0x2029 },
};

pub const Pcre = struct {
    p: *Parser,
    utf: bool,
    use_ucp: bool,
    dollar_endonly: bool,
    newline: Newline = .lf,
    bsr_anycrlf: bool = false,
    settings: parse.PcreInfo = .{},
    /// Capture groups the cursor is inside, outermost first.
    open: std.ArrayList(u32) = .empty,
    /// Where `open` stood when the innermost look-around began.
    look_base: usize = 0,
    in_look: bool = false,
    in_behind: bool = false,
    group_nodes: std.ArrayList(?*const Node) = .empty,
    /// The name of each group, by number; empty for an unnamed one.
    group_names: std.ArrayList([]const u8) = .empty,
    fixups: std.ArrayList(Fixup) = .empty,

    // ---- the whole pattern ----------------------------------------------

    pub fn parsePattern(x: *Pcre, whole: parse.Whole) Error!parse.Parsed {
        const p = x.p;
        // As with `grep -w`, a word-wrapped pattern has no start settings.
        if (whole != .word) try x.startItems();
        if (x.utf and !p.utf8) {
            p.utf8 = true;
            if (!std.unicode.utf8ValidateSlice(p.src)) return p.fail(error.InvalidPattern, 0, "pattern is not valid UTF-8");
        }
        p.unicode_mode = x.utf or x.use_ucp;
        var root = try x.alternation();
        if (p.pos < p.src.len) return p.fail(error.InvalidPattern, p.pos, "unmatched closing parenthesis");
        try x.resolve();
        switch (whole) {
            .none => {},
            .line => root = try x.seq(&.{
                try p.node(.{ .assertion = .text_start }), try x.grouped(root), try p.node(.{ .assertion = .text_end }),
            }),
            .word => {
                const word = try x.shorthand('w');
                root = try x.seq(&.{
                    try x.lookNode(word, false, true), try x.grouped(root), try x.lookNode(word, true, true),
                });
            },
        }
        x.settings.utf8 = x.utf;
        x.settings.ucp = x.use_ucp;
        x.settings.group_nodes = x.group_nodes.items;
        var names: std.ArrayList(parse.Name) = .empty;
        for (x.group_names.items, 1..) |name, i| {
            if (name.len > 0) try names.append(p.arena, .{ .name = name, .index = @intCast(i) });
        }
        return .{ .root = root, .group_count = p.group_count, .names = names.items, .pcre = x.settings };
    }

    fn noGroup(x: *Pcre, at: usize) Error {
        return x.p.fail(error.InvalidPattern, at, "reference to non-existent subpattern");
    }

    fn resolve(x: *Pcre) Error!void {
        const p = x.p;
        for (x.fixups.items) |f| {
            var found: std.ArrayList(u32) = .empty;
            if (f.name.len > 0) {
                for (x.group_names.items, 1..) |name, i| {
                    if (std.mem.eql(u8, name, f.name)) try found.append(p.arena, @intCast(i));
                }
            } else if (f.number <= p.group_count) {
                try found.append(p.arena, f.number);
            }
            // `(?(R)` and `(?(R1)` test for recursion unless a group has the name.
            if (f.what == .cond_bare and found.items.len == 0 and f.name[0] == 'R') {
                var list: []const u32 = &.{};
                if (f.name.len > 1) {
                    const g = std.fmt.parseInt(u32, f.name[1..], 10) catch return x.noGroup(f.pos);
                    if (g > p.group_count) return x.noGroup(f.pos);
                    list = try p.arena.dupe(u32, &.{g});
                }
                f.node.cond.when = .{ .recursion = list };
                continue;
            }
            if (found.items.len == 0) return x.noGroup(f.pos);
            switch (f.what) {
                .backref => {
                    f.node.backref.index = found.items[0];
                    f.node.backref.also = found.items[1..];
                },
                .call => f.node.call = found.items[0],
                .cond, .cond_bare => f.node.cond.when = .{ .groups = found.items },
                .cond_recursion => f.node.cond.when = .{ .recursion = found.items },
                .scan => {
                    try f.list.?.appendSlice(p.arena, found.items);
                    f.node.scan.groups = f.list.?.items;
                },
            }
        }
    }

    /// The `(*...)` settings that may only stand at the start of the pattern.
    fn startItems(x: *Pcre) Error!void {
        const p = x.p;
        while (p.startsWith("(*")) {
            const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, ')') orelse return;
            const item = p.src[p.pos + 2 .. close];
            const eql = struct {
                fn f(a: []const u8, b: []const u8) bool {
                    return std.mem.eql(u8, a, b);
                }
            }.f;
            if (eql(item, "UTF") or eql(item, "UTF8")) {
                x.utf = true;
            } else if (eql(item, "UCP")) {
                x.use_ucp = true;
            } else if (std.meta.stringToEnum(enum { CR, LF, CRLF, ANYCRLF, ANY, NUL }, item)) |n| {
                x.newline = switch (n) {
                    .CR => .cr,
                    .LF => .lf,
                    .CRLF => .crlf,
                    .ANYCRLF => .anycrlf,
                    .ANY => .any,
                    .NUL => .nul,
                };
            } else if (eql(item, "BSR_ANYCRLF")) {
                x.bsr_anycrlf = true;
            } else if (eql(item, "BSR_UNICODE")) {
                x.bsr_anycrlf = false;
            } else if (eql(item, "NOTEMPTY")) {
                x.settings.not_empty = true;
            } else if (eql(item, "NOTEMPTY_ATSTART")) {
                x.settings.not_empty_at_start = true;
            } else if (eql(item, "NO_START_OPT")) {
                x.settings.no_start_opt = true;
            } else if (eql(item, "CASELESS_RESTRICT")) {
                p.flags.restrict_case = true;
            } else if (eql(item, "TURKISH_CASING")) {
                if (!x.utf and !x.use_ucp) return p.fail(error.InvalidPattern, p.pos, "(*TURKISH_CASING) requires (*UTF) or (*UCP)");
                p.flags.turkish_case = true;
            } else if (eql(item, "NO_AUTO_POSSESS") or eql(item, "NO_DOTSTAR_ANCHOR") or eql(item, "NO_JIT")) {
                // Optimisations this engine does not have.
            } else if (std.mem.startsWith(u8, item, "LIMIT_MATCH=")) {
                x.settings.match_limit = std.fmt.parseInt(u32, item["LIMIT_MATCH=".len..], 10) catch
                    return p.fail(error.InvalidPattern, p.pos, "(*VERB) not recognized or malformed");
            } else if (std.mem.startsWith(u8, item, "LIMIT_DEPTH=") or std.mem.startsWith(u8, item, "LIMIT_HEAP=")) {
                // `Limits` already bounds memory.
            } else return;
            p.pos = close + 1;
        }
    }

    // ---- node helpers ---------------------------------------------------

    fn seq(x: *Pcre, items: []const *const Node) Error!*const Node {
        return x.p.node(.{ .concat = try x.p.arena.dupe(*const Node, items) });
    }

    fn either(x: *Pcre, items: []const *const Node) Error!*const Node {
        return x.p.node(.{ .alt = try x.p.arena.dupe(*const Node, items) });
    }

    fn grouped(x: *Pcre, sub: *const Node) Error!*const Node {
        return x.p.node(.{ .group = .{ .sub = sub, .index = null } });
    }

    fn lookNode(x: *Pcre, sub: *const Node, ahead: bool, negate: bool) Error!*const Node {
        return x.p.node(.{ .look = .{ .sub = sub, .ahead = ahead, .negate = negate } });
    }

    fn many(x: *Pcre, sub: *const Node, min: u32) Error!*const Node {
        return x.p.node(.{ .repeat = .{ .sub = sub, .min = min, .max = null, .greed = .greedy } });
    }

    fn optional(x: *Pcre, sub: *const Node) Error!*const Node {
        return x.p.node(.{ .repeat = .{ .sub = sub, .min = 0, .max = 1, .greed = .greedy } });
    }

    // ---- classes --------------------------------------------------------

    fn addRange(x: *Pcre, cls: *Class, lo: u21, hi: u21) Error!void {
        // Outside UTF mode only the values that fit in a byte exist.
        if (x.utf) return x.p.classAddRange(cls, lo, hi);
        if (lo <= 0xFF) try x.p.classAddRange(cls, lo, @min(hi, 0xFF));
    }

    fn addRanges(x: *Pcre, cls: *Class, ranges: []const ucp.CpRange) Error!void {
        for (ranges) |r| try x.addRange(cls, r.lo, r.hi);
    }

    fn addTable(x: *Pcre, cls: *Class, table: unicode.Table) Error!void {
        var list: std.ArrayList(ucp.CpRange) = .empty;
        try unicode.appendRanges(x.p.scratch, &list, table);
        try x.addRanges(cls, list.items);
    }

    fn addProperty(x: *Pcre, cls: *Class, name: []const u8) Error!void {
        const table = unicode.lookupProperty(name) orelse
            return x.p.fail(error.Unsupported, x.p.pos, "Unicode properties: built without -Dunicode_tables");
        try x.addTable(cls, table);
    }

    /// The members of \d, \s, \w, \h or \v.
    fn shorthandSet(x: *Pcre, letter: u8) Error!Class {
        var cls: Class = .{};
        const f = x.p.flags;
        const wide = x.use_ucp and unicode.enabled;
        switch (letter) {
            'd' => if (wide and !f.ascii_d) {
                try x.addProperty(&cls, "nd");
            } else try x.addRange(&cls, '0', '9'),
            's' => {
                try x.addRange(&cls, '\t', '\r');
                try x.addRange(&cls, ' ', ' ');
                if (wide and !f.ascii_s) {
                    try x.addProperty(&cls, "z");
                    try x.addRanges(&cls, &horizontal);
                    try x.addRanges(&cls, &vertical);
                }
            },
            'w' => if (wide and !f.ascii_w) {
                for ([_][]const u8{ "l", "n", "mn", "pc" }) |n| try x.addProperty(&cls, n);
            } else {
                for ([_][2]u8{ .{ 'a', 'z' }, .{ 'A', 'Z' }, .{ '0', '9' }, .{ '_', '_' } }) |r|
                    try x.addRange(&cls, r[0], r[1]);
            },
            'h' => try x.addRanges(&cls, &horizontal),
            'v' => try x.addRanges(&cls, &vertical),
            else => unreachable,
        }
        return cls;
    }

    fn shorthandClass(x: *Pcre, c: u8) Error!Class {
        var cls = try x.shorthandSet(std.ascii.toLower(c));
        if (std.ascii.isUpper(c)) try x.p.classInvert(&cls);
        return cls;
    }

    fn shorthand(x: *Pcre, c: u8) Error!*const Node {
        var cls = try x.shorthandClass(c);
        return x.p.classNode(&cls);
    }

    fn fromRanges(x: *Pcre, ranges: []const ucp.CpRange) Error!*const Node {
        var cls: Class = .{};
        try x.addRanges(&cls, ranges);
        return x.p.classNode(&cls);
    }

    /// `\p{..}`; the cursor is just past the `p` or `P`.
    fn property(x: *Pcre, negated: bool, at: usize) Error!Class {
        const p = x.p;
        const unknown = "unknown property after \\P or \\p";
        const malformed = "malformed \\P or \\p sequence";
        if (!unicode.enabled) return p.fail(error.Unsupported, at, "Unicode properties: built without -Dunicode_tables");
        var neg = negated;
        var raw: []const u8 = undefined;
        if (p.eat('{')) {
            const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, '}') orelse
                return p.fail(error.InvalidPattern, at, malformed);
            raw = p.src[p.pos..close];
            p.pos = close + 1;
        } else {
            if (p.pos >= p.src.len) return p.fail(error.InvalidPattern, at, malformed);
            raw = p.src[p.pos..][0..1];
            p.pos += 1;
        }
        // Loose matching: white space, '-' and '_' are ignored.
        var buf: [64]u8 = undefined;
        var n: usize = 0;
        for (raw) |c| {
            if (std.ascii.isWhitespace(c) or c == '-' or c == '_') continue;
            if (n == buf.len) return p.fail(error.InvalidPattern, at, unknown);
            buf[n] = std.ascii.toLower(c);
            n += 1;
        }
        var name: []const u8 = buf[0..n];
        if (name.len > 0 and name[0] == '^') {
            neg = !neg;
            name = name[1..];
        }
        var cls: Class = .{};
        // Under caseless matching the three cased categories are one (10.45).
        if (p.flags.ignore_case and (std.mem.eql(u8, name, "lu") or std.mem.eql(u8, name, "ll") or std.mem.eql(u8, name, "lt")))
            name = "lc";
        const parts = more.lookup(name) orelse return p.fail(error.InvalidPattern, at, unknown);
        for (parts.tables) |t| if (t.len > 0) try x.addTable(&cls, t);
        for (parts.chars) |c| try x.addRange(&cls, c, c);
        if (neg) try p.classInvert(&cls);
        return cls;
    }

    fn wideClasses(x: *const Pcre) bool {
        return x.use_ucp and unicode.enabled and !x.p.flags.ascii_posix;
    }

    fn posixClass(x: *Pcre, name: []const u8, at: usize) Error!Class {
        const p = x.p;
        const Name = enum { alnum, alpha, ascii, blank, cntrl, digit, graph, lower, print, punct, space, upper, word, xdigit };
        var n = std.meta.stringToEnum(Name, name) orelse
            return p.fail(error.InvalidPattern, at, "unknown POSIX class name");
        const wide = x.wideClasses();
        // With UCP they are properties, which caseless matching leaves alone.
        if (p.flags.ignore_case and !wide and (n == .lower or n == .upper)) n = .alpha;
        var cls: Class = .{};
        const ascii: []const [2]u8 = switch (n) {
            .alnum => &.{ .{ 'a', 'z' }, .{ 'A', 'Z' }, .{ '0', '9' } },
            .alpha => &.{ .{ 'a', 'z' }, .{ 'A', 'Z' } },
            .ascii => &.{.{ 0, 127 }},
            .blank => &.{ .{ ' ', ' ' }, .{ '\t', '\t' } },
            .cntrl => &.{ .{ 0, 31 }, .{ 127, 127 } },
            .digit => &.{.{ '0', '9' }},
            .graph => &.{.{ 33, 126 }},
            .lower => &.{.{ 'a', 'z' }},
            .print => &.{.{ 32, 126 }},
            .punct => &.{ .{ '!', '/' }, .{ ':', '@' }, .{ '[', '`' }, .{ '{', '~' } },
            .space => &.{ .{ '\t', '\r' }, .{ ' ', ' ' } },
            .upper => &.{.{ 'A', 'Z' }},
            .word => &.{ .{ 'a', 'z' }, .{ 'A', 'Z' }, .{ '0', '9' }, .{ '_', '_' } },
            .xdigit => &.{ .{ '0', '9' }, .{ 'a', 'f' }, .{ 'A', 'F' } },
        };
        if (!wide or n == .ascii) {
            for (ascii) |r| try x.addRange(&cls, r[0], r[1]);
            return cls;
        }
        switch (n) {
            .alnum => for ([_][]const u8{ "l", "n" }) |s| try x.addProperty(&cls, s),
            .alpha => try x.addProperty(&cls, "l"),
            .blank => try x.addRanges(&cls, &horizontal),
            .cntrl => try x.addProperty(&cls, "cc"),
            .digit => if (p.flags.ascii_posix_digit) try x.addRange(&cls, '0', '9') else try x.addProperty(&cls, "nd"),
            .lower => try x.addProperty(&cls, "ll"),
            .upper => try x.addProperty(&cls, "lu"),
            .space => return x.shorthandSet('s'),
            .word => return x.shorthandSet('w'),
            .punct => {
                try x.addProperty(&cls, "p");
                // And the symbols below U+0100.
                var list: std.ArrayList(ucp.CpRange) = .empty;
                try unicode.appendRanges(p.scratch, &list, unicode.lookupProperty("s").?);
                for (list.items) |r| {
                    if (r.lo < 0x100) try x.addRange(&cls, r.lo, @min(r.hi, 0xFF));
                }
            },
            .graph, .print => {
                var all: Class = .{};
                for ([_][]const u8{ "l", "m", "n", "p", "s", "cf" }) |s| try x.addProperty(&all, s);
                var keep: Class = .{};
                for ([_]ucp.CpRange{ .{ .lo = 0x61C, .hi = 0x61C }, .{ .lo = 0x2066, .hi = 0x2069 } }) |r|
                    try x.addRange(&keep, r.lo, r.hi);
                // PCRE2 10.46 counts U+180E as printable, not as graphic.
                if (n == .graph) try x.addRange(&keep, 0x180E, 0x180E);
                try p.classInvert(&keep);
                cls = try p.classIntersect(&all, &keep);
                if (n == .print) try x.addProperty(&cls, "zs");
            },
            .xdigit => {
                for (ascii) |r| try x.addRange(&cls, r[0], r[1]);
                if (!p.flags.ascii_posix_digit) for ([_]ucp.CpRange{ .{ .lo = 0xFF10, .hi = 0xFF19 }, .{ .lo = 0xFF21, .hi = 0xFF26 }, .{ .lo = 0xFF41, .hi = 0xFF46 } }) |r|
                    try x.addRange(&cls, r.lo, r.hi);
            },
            .ascii => unreachable,
        }
        return cls;
    }

    /// An element of a class: a single character, a set already added to
    /// `sets` or `cls`, or nothing (`\E`, `\Q` and the space `xx` mode ignores).
    const Item = union(enum) { char: u21, set, nothing };

    /// What caseless matching folds goes to `cls`; properties and the
    /// shorthands, which it leaves as they are, go to `sets`.
    fn classItem(x: *Pcre, cls: *Class, sets: *Class, quoted: *bool) Error!Item {
        const p = x.p;
        const c = p.src[p.pos];
        if (quoted.*) {
            if (p.startsWith("\\E")) {
                p.pos += 2;
                quoted.* = false;
                return .nothing;
            }
            return .{ .char = x.takeChar() };
        }
        if (p.flags.extended_more and (c == ' ' or c == '\t')) {
            p.pos += 1;
            return .nothing;
        }
        if (c == '[' and p.pos + 1 < p.src.len) {
            const d = p.src[p.pos + 1];
            if (d == ':' or d == '.' or d == '=') if (x.posixEnd(p.pos)) |end| {
                const at = p.pos;
                if (d != ':') return p.fail(error.InvalidPattern, at, "POSIX collating elements are not supported");
                var name = p.src[at + 2 .. end];
                const neg = name.len > 0 and name[0] == '^';
                if (neg) name = name[1..];
                var found = try x.posixClass(name, at);
                if (neg) try p.classInvert(&found);
                try p.classUnion(if (x.wideClasses() and !std.mem.eql(u8, name, "ascii")) sets else cls, found);
                p.pos = end + 2;
                return .set;
            };
        }
        if (c != '\\') return .{ .char = x.takeChar() };
        const at = p.pos;
        p.pos += 1;
        if (p.pos >= p.src.len) return p.fail(error.InvalidPattern, at, "\\ at end of pattern");
        const e = p.src[p.pos];
        if (e >= 0x80) return .{ .char = x.takeChar() };
        p.pos += 1;
        switch (e) {
            'Q' => {
                quoted.* = true;
                return .nothing;
            },
            'E' => return .nothing,
            'b' => return .{ .char = 8 },
            'd', 'D', 's', 'S', 'w', 'W', 'h', 'H', 'v', 'V' => {
                try p.classUnion(sets, try x.shorthandClass(e));
                return .set;
            },
            'p', 'P' => {
                try p.classUnion(sets, try x.property(e == 'P', at));
                return .set;
            },
            'N' => {
                if (p.startsWith("{U+")) return .{ .char = try x.namedCodePoint(at) };
                return p.fail(error.InvalidPattern, at, "\\N is not supported in a class");
            },
            'B', 'R', 'X' => return p.fail(error.InvalidPattern, at, "escape sequence is invalid in character class"),
            '0'...'7' => {
                p.pos -= 1;
                return .{ .char = try x.octal(at) };
            },
            '8', '9', 'g', 'k' => return .{ .char = e },
            else => return .{ .char = try x.charEscape(e, at) },
        }
    }

    /// Where the `:]`, `.]` or `=]` of a POSIX item opened at `i` starts.
    fn posixEnd(x: *Pcre, i: usize) ?usize {
        const s = x.p.src;
        const term = s[i + 1];
        var j = i + 2;
        while (j + 1 < s.len) : (j += 1) {
            if (s[j] == '\\') {
                j += 1;
            } else if (s[j] == ']' or (s[j] == '[' and s[j + 1] == term)) {
                return null;
            } else if (s[j] == term and s[j + 1] == ']') return j;
        }
        return null;
    }

    fn takeChar(x: *Pcre) u21 {
        const p = x.p;
        if (x.utf and p.src[p.pos] >= 0x80) {
            const d = p.decodeAt(p.pos);
            p.pos += d.len;
            return d.cp;
        }
        p.pos += 1;
        return p.src[p.pos - 1];
    }

    /// Cursor just past `[`.
    fn class(x: *Pcre, open: usize) Error!Atom {
        const p = x.p;
        const unterminated = "missing terminating ] for character class";
        // [[:<:]] and [[:>:]]: the start and the end of a word.
        for ([_][]const u8{ "[:<:]]", "[:>:]]" }, 0..) |word, i| {
            if (!p.startsWith(word)) continue;
            p.pos += word.len;
            const w = try x.shorthand('w');
            const side = try x.lookNode(w, i == 0, false);
            return .{ .node = try x.seq(&.{ try x.boundary(false), side }), .kind = .none };
        }
        if (p.pos < p.src.len and std.mem.indexOfScalar(u8, ":.=", p.src[p.pos]) != null and x.posixEnd(open) != null)
            return p.fail(error.InvalidPattern, open, "POSIX named classes are supported only within a class");
        // An empty \Q..\E may stand before the '^'.
        while (p.startsWith("\\E") or p.startsWith("\\Q\\E")) p.pos += if (p.src[p.pos + 1] == 'E') 2 else 4;
        const negate = p.eat('^');
        var cls: Class = .{};
        var sets: Class = .{};
        var quoted = false;
        var first = true;
        while (true) {
            if (p.pos >= p.src.len) return p.fail(error.InvalidPattern, open, unterminated);
            if (!quoted and !first and p.src[p.pos] == ']') break;
            const item = try x.classItem(&cls, &sets, &quoted);
            if (item == .nothing) continue;
            first = false;
            // A range?
            if (!quoted and p.pos + 1 < p.src.len and p.src[p.pos] == '-' and p.src[p.pos + 1] != ']') {
                const dash = p.pos;
                const invalid = "invalid range in character class";
                p.pos += 1;
                if (item == .set) return p.fail(error.InvalidPattern, dash, invalid);
                var hi: Item = .nothing;
                while (hi == .nothing) {
                    if (p.pos >= p.src.len) return p.fail(error.InvalidPattern, open, unterminated);
                    if (!quoted and p.src[p.pos] == ']') break;
                    var unused: Class = .{};
                    hi = try x.classItem(&unused, &unused, &quoted);
                }
                switch (hi) {
                    .nothing => {
                        try x.addRange(&cls, item.char, item.char);
                        try x.addRange(&cls, '-', '-');
                    },
                    .set => return p.fail(error.InvalidPattern, dash, invalid),
                    .char => |h| {
                        if (h < item.char) return p.fail(error.InvalidPattern, dash, "range out of order in character class");
                        try x.addRange(&cls, item.char, h);
                    },
                }
                continue;
            }
            if (item == .char) try x.addRange(&cls, item.char, item.char);
        }
        p.pos += 1; // ']'
        if (p.flags.ignore_case) try p.classFoldCase(&cls);
        try p.classUnion(&cls, sets);
        if (negate) try p.classInvert(&cls);
        return .{ .node = try p.classNode(&cls) };
    }

    // ---- escapes --------------------------------------------------------

    fn codePoint(x: *Pcre, v: u64, at: usize) Error!u21 {
        const p = x.p;
        if (v > (if (x.utf) @as(u64, ucp.max_scalar) else 0xFF))
            return p.fail(error.InvalidPattern, at, "character code point value is too large");
        if (x.utf and v >= 0xD800 and v <= 0xDFFF)
            return p.fail(error.InvalidPattern, at, "disallowed Unicode surrogate code point");
        return @intCast(v);
    }

    const no_digits = "digits missing after \\x or in \\x{} or \\o{} or \\N{U+}";

    /// Digits in `base` up to the closing brace; the cursor is past the `{`.
    fn braced(x: *Pcre, base: u8, at: usize) Error!u21 {
        const p = x.p;
        while (p.eat(' ') or p.eat('\t')) {}
        var v: u64 = 0;
        var n: usize = 0;
        while (p.peek()) |c| : (p.pos += 1) {
            const d = std.fmt.charToDigit(c, base) catch break;
            v = @min(v * base + d, 1 << 32);
            n += 1;
        }
        while (p.eat(' ') or p.eat('\t')) {}
        if (n == 0 or !p.eat('}')) return p.fail(error.InvalidPattern, at, no_digits);
        return x.codePoint(v, at);
    }

    fn namedCodePoint(x: *Pcre, at: usize) Error!u21 {
        const p = x.p;
        if (!x.utf) return p.fail(error.InvalidPattern, at, "\\N{U+dddd} is supported only in Unicode (UTF) mode");
        p.pos += 3; // "{U+"
        return x.braced(16, at);
    }

    /// Up to three octal digits.
    fn octal(x: *Pcre, at: usize) Error!u21 {
        const p = x.p;
        var v: u64 = 0;
        var n: usize = 0;
        while (n < 3 and p.pos < p.src.len and p.src[p.pos] >= '0' and p.src[p.pos] <= '7') : (p.pos += 1) {
            v = v * 8 + (p.src[p.pos] - '0');
            n += 1;
        }
        return x.codePoint(v, at);
    }

    /// An escape that stands for one character; the cursor is past `c`.
    fn charEscape(x: *Pcre, c: u8, at: usize) Error!u21 {
        const p = x.p;
        switch (c) {
            'a' => return 7,
            'e' => return 27,
            'f' => return 12,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'c' => {
                const d = p.peek() orelse return p.fail(error.InvalidPattern, at, "\\c at end of pattern");
                if (d < 32 or d > 126) return p.fail(error.InvalidPattern, at, "\\c must be followed by a printable ASCII character");
                p.pos += 1;
                return std.ascii.toUpper(d) ^ 0x40;
            },
            'o' => {
                if (!p.eat('{')) return p.fail(error.InvalidPattern, at, "missing opening brace after \\o");
                return x.braced(8, at);
            },
            'x' => {
                if (p.eat('{')) return x.braced(16, at);
                var v: u32 = 0;
                var n: usize = 0;
                while (n < 2 and p.pos < p.src.len and std.ascii.isHex(p.src[p.pos])) : (p.pos += 1) {
                    v = v * 16 + (std.fmt.charToDigit(p.src[p.pos], 16) catch unreachable);
                    n += 1;
                }
                if (n == 0) return p.fail(error.InvalidPattern, at, no_digits);
                return @intCast(v);
            },
            'F', 'L', 'l', 'U', 'u' => return p.fail(error.InvalidPattern, at, "PCRE2 does not support \\F, \\L, \\l, \\N{name}, \\U, or \\u"),
            else => {
                if (std.ascii.isAlphanumeric(c)) return p.fail(error.InvalidPattern, at, "unrecognized character follows \\");
                return c;
            },
        }
    }

    fn boundary(x: *Pcre, negate: bool) Error!*const Node {
        const a: ast.Assertion = if (!x.use_ucp or x.p.flags.ascii_w)
            (if (negate) .ascii_not_boundary else .ascii_boundary)
        else if (x.utf)
            (if (negate) .ucp_not_boundary else .ucp_boundary)
        else
            (if (negate) .latin1_not_boundary else .latin1_boundary);
        return x.p.node(.{ .assertion = a });
    }

    fn backrefNode(x: *Pcre, number: u32, name: []const u8, at: usize) Error!*const Node {
        const p = x.p;
        const n = try p.arena.create(Node);
        n.* = .{ .backref = .{ .index = number, .ignore_case = p.flags.ignore_case } };
        try x.fixups.append(p.arena, .{ .node = n, .number = number, .name = name, .pos = at, .what = .backref });
        return n;
    }

    fn callNode(x: *Pcre, number: u32, name: []const u8, at: usize) Error!*const Node {
        const p = x.p;
        const n = try p.arena.create(Node);
        n.* = .{ .call = number };
        // Group 0 is the whole pattern.
        if (number != 0 or name.len > 0)
            try x.fixups.append(p.arena, .{ .node = n, .number = number, .name = name, .pos = at, .what = .call });
        return n;
    }

    const Reference = union(enum) { number: u32, name: []const u8 };

    /// A group number (absolute, or relative with a sign) or a name, ending at
    /// `close`; without a `close`, a number only.
    fn reference(x: *Pcre, close: ?u8, at: usize) Error!Reference {
        const p = x.p;
        const malformed = "malformed group reference";
        var sign: u8 = 0;
        if (p.peek()) |c| if (c == '+' or c == '-') {
            sign = c;
            p.pos += 1;
        };
        if (p.number()) |v| {
            if (close) |d| if (!p.eat(d)) return p.fail(error.InvalidPattern, at, malformed);
            var n: u32 = v;
            if (sign != 0) {
                if (v == 0) return x.noGroup(at);
                if (sign == '+') {
                    n = std.math.add(u32, p.group_count, v) catch std.math.maxInt(u32);
                } else {
                    if (v > p.group_count) return x.noGroup(at);
                    n = p.group_count - v + 1;
                }
            }
            return .{ .number = n };
        }
        if (sign != 0 or close == null) return p.fail(error.InvalidPattern, at, malformed);
        return .{ .name = try x.groupName(close.?, at) };
    }

    fn groupName(x: *Pcre, close: u8, at: usize) Error![]const u8 {
        const p = x.p;
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) {
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or (x.utf and c >= 0x80))) break;
        }
        const name = p.src[start..p.pos];
        if (name.len == 0) return p.fail(error.InvalidPattern, at, "subpattern name expected");
        if (std.ascii.isDigit(name[0])) return p.fail(error.InvalidPattern, start, "subpattern name must start with a non-digit");
        if (name.len > 128) return p.fail(error.InvalidPattern, start, "subpattern name is too long");
        if (!p.eat(close)) return p.fail(error.InvalidPattern, at, "syntax error in subpattern name (missing terminator?)");
        return name;
    }

    fn refBackref(x: *Pcre, r: Reference, at: usize) Error!*const Node {
        return switch (r) {
            .number => |n| if (n == 0) x.noGroup(at) else x.backrefNode(n, "", at),
            .name => |s| x.backrefNode(0, s, at),
        };
    }

    fn refCall(x: *Pcre, r: Reference, at: usize) Error!*const Node {
        return switch (r) {
            .number => |n| x.callNode(n, "", at),
            .name => |s| x.callNode(0, s, at),
        };
    }

    /// Cursor at the backslash.
    fn escape(x: *Pcre) Error!?Atom {
        const p = x.p;
        const at = p.pos;
        p.pos += 1;
        const c = p.peek() orelse return p.fail(error.InvalidPattern, at, "\\ at end of pattern");
        if (c >= 0x80) return .{ .node = try p.literalCp(x.takeChar()) };
        p.pos += 1;
        switch (c) {
            'd', 'D', 's', 'S', 'w', 'W', 'h', 'H', 'v', 'V' => return .{ .node = try x.shorthand(c) },
            'p', 'P' => {
                var cls = try x.property(c == 'P', at);
                return .{ .node = try p.classNode(&cls) };
            },
            'b', 'B' => return .{ .node = try x.boundary(c == 'B'), .kind = .none },
            'A' => return .{ .node = try p.node(.{ .assertion = .text_start }), .kind = .none },
            'z' => return .{ .node = try p.node(.{ .assertion = .text_end }), .kind = .none },
            'Z' => return .{ .node = try x.beforeFinalNewline(), .kind = .none },
            'G' => return .{ .node = try p.node(.{ .assertion = .search_start }), .kind = .none },
            'K' => {
                if (x.in_look) return p.fail(error.InvalidPattern, at, "\\K is not allowed in lookarounds");
                return .{ .node = try p.node(.match_reset), .kind = .none };
            },
            'N' => {
                if (p.startsWith("{U+")) return .{ .node = try p.literalCp(try x.namedCodePoint(at)) };
                return .{ .node = try x.dot(false) };
            },
            'C' => {
                if (x.in_behind and x.utf) return p.fail(error.InvalidPattern, at, "\\C is not allowed in a lookbehind assertion in UTF-8 mode");
                return .{ .node = try p.node(.any_byte) };
            },
            'R', 'X' => {
                if (x.in_behind and c == 'X') return p.fail(error.InvalidPattern, at, "\\X is not allowed in a lookbehind assertion");
                return .{ .node = if (c == 'R') try x.lineBreak() else try x.grapheme() };
            },
            'E' => return null,
            'g' => {
                if (p.eat('{')) return .{ .node = try x.refBackref(try x.reference('}', at), at) };
                if (p.eat('<')) return .{ .node = try x.refCall(try x.reference('>', at), at) };
                if (p.eat('\'')) return .{ .node = try x.refCall(try x.reference('\'', at), at) };
                return .{ .node = try x.refBackref(try x.reference(null, at), at) };
            },
            'k' => {
                const close: u8 = if (p.eat('<'))
                    '>'
                else if (p.eat('\''))
                    '\''
                else if (p.eat('{'))
                    '}'
                else
                    return p.fail(error.InvalidPattern, at, "\\k is not followed by a braced, angle-bracketed, or quoted name");
                return .{ .node = try x.backrefNode(0, try x.groupName(close, at), at) };
            },
            '0' => {
                p.pos -= 1;
                return .{ .node = try p.literalCp(try x.octal(at)) };
            },
            '1'...'9' => {
                p.pos -= 1;
                const n = p.number().?;
                // Below 8, or with that many groups so far, a back-reference;
                // otherwise octal.
                if (n >= 8 and n > p.group_count and c <= '7') {
                    p.pos = at + 1;
                    return .{ .node = try p.literalCp(try x.octal(at)) };
                }
                return .{ .node = try x.backrefNode(n, "", at) };
            },
            else => return .{ .node = try p.literalCp(try x.charEscape(c, at)) },
        }
    }

    // ---- newlines -------------------------------------------------------

    fn chr(x: *Pcre, c: u8) Error!*const Node {
        return x.p.node(.{ .byte = c });
    }

    fn charSet(x: *Pcre, ranges: []const ucp.CpRange, negate: bool) Error!*const Node {
        var cls: Class = .{};
        try x.addRanges(&cls, ranges);
        if (negate) try x.p.classInvert(&cls);
        return x.p.classNode(&cls);
    }

    fn crLf(x: *Pcre) Error!*const Node {
        return x.seq(&.{ try x.chr('\r'), try x.chr('\n') });
    }

    /// The newline sequence of the pattern's convention.
    fn newlineNode(x: *Pcre) Error!*const Node {
        return switch (x.newline) {
            .lf => x.chr('\n'),
            .cr => x.chr('\r'),
            .nul => x.chr(0),
            .crlf => x.crLf(),
            .anycrlf => x.either(&.{ try x.crLf(), try x.chr('\r'), try x.chr('\n') }),
            .any => x.either(&.{ try x.crLf(), try x.charSet(&vertical, false) }),
        };
    }

    /// `.`, or with `all` false also `\N`.
    fn dot(x: *Pcre, all: bool) Error!*const Node {
        const p = x.p;
        if (all) return p.node(.{ .any = true });
        const cr: ucp.CpRange = .{ .lo = '\r', .hi = '\r' };
        const lf: ucp.CpRange = .{ .lo = '\n', .hi = '\n' };
        return switch (x.newline) {
            .lf => p.node(.{ .any = false }),
            .cr => x.charSet(&.{cr}, true),
            .nul => x.charSet(&.{.{ .lo = 0, .hi = 0 }}, true),
            .anycrlf => x.charSet(&.{ cr, lf }, true),
            .any => x.charSet(&vertical, true),
            .crlf => x.grouped(try x.seq(&.{
                try x.lookNode(try x.crLf(), true, true),
                try p.node(.{ .any = true }),
            })),
        };
    }

    /// `\Z`, and `$` without (?m) unless it means the very end.
    fn beforeFinalNewline(x: *Pcre) Error!*const Node {
        const p = x.p;
        if (x.newline == .lf) return p.node(.{ .assertion = .text_end_or_final_newline });
        const tail = try x.seq(&.{ try x.optional(try x.newlineNode()), try p.node(.{ .assertion = .text_end }) });
        return x.lookNode(tail, true, false);
    }

    fn anchor(x: *Pcre, c: u8) Error!*const Node {
        const p = x.p;
        const multi = p.flags.line_anchors;
        if (c == '^') {
            if (!multi) return p.node(.{ .assertion = .text_start });
            // In multiline mode `^` does not match after a final newline.
            if (x.newline == .lf) return p.node(.{ .assertion = .inner_line_start });
            const after = try x.seq(&.{
                try x.lookNode(try x.newlineNode(), false, false),
                try x.lookNode(try p.node(.{ .assertion = .text_end }), true, true),
            });
            return x.grouped(try x.either(&.{ try p.node(.{ .assertion = .text_start }), after }));
        }
        if (!multi) return if (x.dollar_endonly) p.node(.{ .assertion = .text_end }) else x.beforeFinalNewline();
        if (x.newline == .lf) return p.node(.{ .assertion = .line_end });
        return x.lookNode(try x.either(&.{ try x.newlineNode(), try p.node(.{ .assertion = .text_end }) }), true, false);
    }

    /// `\R`.
    fn lineBreak(x: *Pcre) Error!*const Node {
        const single = if (x.bsr_anycrlf)
            try x.charSet(&.{ .{ .lo = '\n', .hi = '\n' }, .{ .lo = '\r', .hi = '\r' } }, false)
        else
            try x.charSet(&vertical, false);
        return x.p.node(.{ .atomic = try x.either(&.{ try x.crLf(), single }) });
    }

    fn tables(x: *Pcre, list: []const unicode.Table) Error!*const Node {
        var cls: Class = .{};
        for (list) |t| try x.addTable(&cls, t);
        return x.p.classNode(&cls);
    }

    /// `\X`: an extended grapheme cluster by the rules pcre2pattern(3) gives
    /// (UAX #29), treated as atomic.
    fn grapheme(x: *Pcre) Error!*const Node {
        const p = x.p;
        if (!x.utf or !unicode.enabled)
            return p.node(.{ .atomic = try x.either(&.{ try x.crLf(), try p.node(.{ .any = true }) }) });

        const g = more.grapheme;
        const control = try x.tables(&.{ g.control, g.cr, g.lf });
        var cls: Class = .{};
        for ([_]unicode.Table{ g.control, g.cr, g.lf }) |t| try x.addTable(&cls, t);
        try p.classInvert(&cls);
        const other = try p.classNode(&cls);

        const extend = try x.tables(&.{ g.extend, g.zwj });
        const trailing = try x.tables(&.{ g.extend, g.zwj, g.spacing_mark });
        const zwj = try x.tables(&.{g.zwj});
        const pict = try x.tables(&.{g.extended_pictographic});
        const regional = try x.tables(&.{g.regional_indicator});
        const l = try x.tables(&.{g.l});
        const v = try x.tables(&.{g.v});
        const t = try x.tables(&.{g.t});
        const lv = try x.tables(&.{g.lv});
        const lvt = try x.tables(&.{g.lvt});

        const hangul = try x.either(&.{
            try x.seq(&.{ try x.many(l, 0), try x.either(&.{
                try x.seq(&.{ try x.many(v, 1), try x.many(t, 0) }),
                try x.seq(&.{ lv, try x.many(v, 0), try x.many(t, 0) }),
                try x.seq(&.{ lvt, try x.many(t, 0) }),
            }) }),
            try x.many(l, 1),
            try x.many(t, 1),
        });
        const flag = try x.seq(&.{ regional, try x.optional(regional) });
        const joined = try x.seq(&.{ zwj, pict });
        const emoji = try x.seq(&.{ pict, try x.many(try x.grouped(try x.seq(&.{ try x.many(extend, 0), joined })), 0) });
        const cluster = try x.seq(&.{
            try x.many(try x.tables(&.{g.prepend}), 0),
            try x.grouped(try x.either(&.{ hangul, flag, emoji, other })),
            try x.many(trailing, 0),
        });
        return p.node(.{ .atomic = try x.either(&.{ try x.crLf(), control, cluster }) });
    }

    // ---- sequences and quantifiers --------------------------------------

    fn alternation(x: *Pcre) Error!*const Node {
        const p = x.p;
        try p.enter();
        defer p.leave();
        const first = try x.concat();
        if (p.peek() != '|') return first;
        var alts: std.ArrayList(*const Node) = .empty;
        try alts.append(p.arena, first);
        while (p.eat('|')) try alts.append(p.arena, try x.concat());
        return p.node(.{ .alt = alts.items });
    }

    /// Past `(?#` comments and what `x` mode makes invisible.
    fn skipIgnored(x: *Pcre) Error!void {
        const p = x.p;
        while (p.peek()) |c| {
            if (p.startsWith("(?#")) {
                const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, ')') orelse
                    return p.fail(error.InvalidPattern, p.pos, "missing ) after (?# comment");
                p.pos = close + 1;
            } else if (p.flags.extended and (c == ' ' or (c >= '\t' and c <= '\r'))) {
                p.pos += 1;
            } else if (p.flags.extended and c == '#') {
                while (p.peek()) |d| {
                    p.pos += 1;
                    if (d == '\n') break;
                }
            } else return;
        }
    }

    fn concat(x: *Pcre) Error!*const Node {
        const p = x.p;
        var items: std.ArrayList(*const Node) = .empty;
        while (true) {
            try x.skipIgnored();
            const c = p.peek() orelse break;
            if (c == '|' or c == ')') break;
            if (p.startsWith("\\Q")) {
                p.pos += 2;
                const end = std.mem.indexOfPos(u8, p.src, p.pos, "\\E") orelse p.src.len;
                while (p.pos < end) {
                    const item = try p.literalCp(x.takeChar());
                    // A quantifier applies to the last character only.
                    if (p.pos < end) {
                        try items.append(p.arena, item);
                    } else {
                        if (p.startsWith("\\E")) p.pos += 2;
                        try items.append(p.arena, try x.quantified(.{ .node = item }, p.depth));
                    }
                }
                if (p.startsWith("\\E")) p.pos += 2;
                continue;
            }
            const outer_deepest = p.deepest;
            defer p.deepest = @max(p.deepest, outer_deepest);
            p.deepest = p.depth;
            const found = (try x.atom()) orelse continue;
            try items.append(p.arena, try x.quantified(found, p.depth));
        }
        return switch (items.items.len) {
            0 => p.node(.empty),
            1 => items.items[0],
            else => p.node(.{ .concat = items.items }),
        };
    }

    const Quant = struct { min: u32, max: ?u32 };

    /// A quantifier at the cursor, or null with the cursor unmoved.
    fn quantifier(x: *Pcre) Error!?Quant {
        const p = x.p;
        const c = p.peek() orelse return null;
        switch (c) {
            '*', '+', '?' => {
                p.pos += 1;
                return .{ .min = if (c == '+') 1 else 0, .max = if (c == '?') 1 else null };
            },
            '{' => {},
            else => return null,
        }
        const save = p.pos;
        p.pos += 1;
        while (p.eat(' ') or p.eat('\t')) {}
        const lo = p.number();
        while (p.eat(' ') or p.eat('\t')) {}
        var hi = lo;
        if (p.eat(',')) {
            while (p.eat(' ') or p.eat('\t')) {}
            hi = p.number();
            while (p.eat(' ') or p.eat('\t')) {}
        }
        if (!p.eat('}') or (lo == null and hi == null)) {
            p.pos = save;
            return null;
        }
        const min = lo orelse 0;
        if (hi) |m| if (m < min) return p.fail(error.InvalidPattern, save, "numbers out of order in {} quantifier");
        if (min > p.limits.max_repeat or (hi orelse 0) > p.limits.max_repeat)
            return p.fail(error.LimitExceeded, save, "number too big in {} quantifier");
        return .{ .min = min, .max = hi };
    }

    const not_repeatable = "quantifier does not follow a repeatable item";

    fn quantified(x: *Pcre, found: Atom, depth: u32) Error!*const Node {
        const p = x.p;
        const height = p.deepest -| depth;
        try x.skipIgnored();
        const at = p.pos;
        const q = (try x.quantifier()) orelse return found.node;
        if (found.kind == .none) return p.fail(error.InvalidPattern, at, not_repeatable);
        try x.skipIgnored();
        var greed: ast.Greed = .greedy;
        if (p.eat('?')) {
            greed = .lazy;
        } else if (p.eat('+')) greed = .possessive;
        if (p.flags.swap_greed) greed = switch (greed) {
            .greedy => .lazy,
            .lazy => .greedy,
            .possessive => .possessive,
        };
        try x.skipIgnored();
        const next = p.pos;
        if (try x.quantifier() != null) return p.fail(error.InvalidPattern, next, not_repeatable);
        if (depth +| height +| 1 > p.limits.max_depth) return p.fail(error.LimitExceeded, at, "pattern nesting too deep");
        p.deepest = @max(p.deepest, depth +| height +| 1);
        var max = q.max;
        if (found.kind == .look and max == null) max = q.min +| 1;
        return p.node(.{ .repeat = .{ .sub = found.node, .min = q.min, .max = max, .greed = greed } });
    }

    /// One item; null for what produces no node.
    fn atom(x: *Pcre) Error!?Atom {
        const p = x.p;
        const at = p.pos;
        switch (p.src[p.pos]) {
            '(' => return x.group(),
            '[' => {
                p.pos += 1;
                return try x.class(at);
            },
            '.' => {
                p.pos += 1;
                return .{ .node = try x.dot(p.flags.dot_all) };
            },
            '^', '$' => |c| {
                p.pos += 1;
                return .{ .node = try x.anchor(c), .kind = .none };
            },
            '\\' => return x.escape(),
            '*', '+', '?' => return p.fail(error.InvalidPattern, at, not_repeatable),
            '{' => {
                if (try x.quantifier() != null) return p.fail(error.InvalidPattern, at, not_repeatable);
                p.pos += 1;
                return .{ .node = try p.literal('{') };
            },
            else => return .{ .node = try p.literalCp(x.takeChar()) },
        }
    }

    // ---- groups ---------------------------------------------------------

    fn closeGroup(x: *Pcre, open: usize) Error!void {
        if (!x.p.eat(')')) return x.p.fail(error.InvalidPattern, open, "missing closing parenthesis");
    }

    /// The body of a group and its `)`; option changes end with it.
    fn body(x: *Pcre, open: usize, saved: parse.Flags) Error!*const Node {
        const sub = try x.alternation();
        try x.closeGroup(open);
        x.p.flags = saved;
        return sub;
    }

    fn capture(x: *Pcre, open: usize, saved: parse.Flags, name: []const u8) Error!Atom {
        const p = x.p;
        p.group_count += 1;
        const index = p.group_count;
        if (index > std.math.maxInt(u16)) return p.fail(error.LimitExceeded, open, "too many capture groups");
        if (index > x.group_nodes.items.len) {
            try x.group_nodes.append(p.arena, null);
            try x.group_names.append(p.arena, "");
        }
        if (name.len > 0) {
            for (x.group_names.items, 1..) |other, i| {
                if (i == index or !std.mem.eql(u8, other, name)) continue;
                if (!p.flags.dupnames) return p.fail(error.InvalidPattern, open, "two named subpatterns have the same name (PCRE2_DUPNAMES not set)");
            }
            x.group_names.items[index - 1] = name;
        }
        try x.open.append(p.arena, index);
        const sub = try x.body(open, saved);
        _ = x.open.pop();
        const n = try p.node(.{ .group = .{ .sub = sub, .index = index } });
        if (x.group_nodes.items[index - 1] == null) x.group_nodes.items[index - 1] = n;
        return .{ .node = n };
    }

    const Around = struct {
        in_look: bool,
        in_behind: bool,
        base: usize,
    };

    fn enterLook(x: *Pcre, behind: bool) Around {
        const old: Around = .{ .in_look = x.in_look, .in_behind = x.in_behind, .base = x.look_base };
        x.in_look = true;
        x.in_behind = x.in_behind or behind;
        x.look_base = x.open.items.len;
        return old;
    }

    fn leaveLook(x: *Pcre, old: Around) void {
        x.in_look = old.in_look;
        x.in_behind = old.in_behind;
        x.look_base = old.base;
    }

    fn look(x: *Pcre, open: usize, saved: parse.Flags, ahead: bool, negate: bool, atomic: bool) Error!Atom {
        const old = x.enterLook(!ahead);
        const sub = try x.body(open, saved);
        x.leaveLook(old);
        return .{ .node = try x.p.node(.{ .look = .{ .sub = sub, .ahead = ahead, .negate = negate, .atomic = atomic } }), .kind = .look };
    }

    /// `(*scs:(list)pattern)`; the cursor is past the ':'.
    fn scanSubstring(x: *Pcre, open: usize, saved: parse.Flags) Error!Atom {
        const p = x.p;
        const malformed = "(*scan_substring: needs a list of groups";
        if (!p.eat('(')) return p.fail(error.InvalidPattern, p.pos, malformed);
        const list = try p.arena.create(std.ArrayList(u32));
        list.* = .empty;
        const n = try p.arena.create(Node);
        n.* = .{ .scan = .{ .groups = &.{}, .sub = n } };
        while (true) {
            const at = p.pos;
            var fix: Fixup = .{ .node = n, .pos = at, .what = .scan, .list = list };
            if (p.eat('<')) {
                fix.name = try x.groupName('>', at);
            } else if (p.eat('\'')) {
                fix.name = try x.groupName('\'', at);
            } else {
                var sign: u8 = 0;
                if (p.peek()) |c| if (c == '+' or c == '-') {
                    sign = c;
                    p.pos += 1;
                };
                var v = p.number() orelse return p.fail(error.InvalidPattern, at, malformed);
                if (sign == '+') v = std.math.add(u32, p.group_count, v) catch std.math.maxInt(u32);
                if (sign == '-') {
                    if (v > p.group_count) return x.noGroup(at);
                    v = p.group_count - v + 1;
                }
                if (v == 0) return x.noGroup(at);
                fix.number = v;
            }
            try x.fixups.append(p.arena, fix);
            if (!p.eat(',')) break;
        }
        if (!p.eat(')')) return p.fail(error.InvalidPattern, p.pos, malformed);
        const old = x.enterLook(false);
        const sub = try x.body(open, saved);
        x.leaveLook(old);
        n.scan.sub = sub;
        return .{ .node = n, .kind = .look };
    }

    /// Cursor at '('.
    fn group(x: *Pcre) Error!?Atom {
        const p = x.p;
        const open = p.pos;
        const saved = p.flags;
        p.pos += 1;
        if (p.eat('*')) return try x.starItem(open, saved);
        if (!p.eat('?')) {
            if (saved.no_capture) return .{ .node = try x.grouped(try x.body(open, saved)) };
            return try x.capture(open, saved, "");
        }
        const c = p.peek() orelse return p.fail(error.InvalidPattern, open, "missing closing parenthesis");
        p.pos += 1;
        switch (c) {
            ':' => return .{ .node = try x.grouped(try x.body(open, saved)) },
            '>' => return .{ .node = try p.node(.{ .atomic = try x.body(open, saved) }) },
            '=' => return try x.look(open, saved, true, false, true),
            '!' => return try x.look(open, saved, true, true, true),
            '*' => return try x.look(open, saved, true, false, false),
            '<' => {
                if (p.eat('=')) return try x.look(open, saved, false, false, true);
                if (p.eat('!')) return try x.look(open, saved, false, true, true);
                if (p.eat('*')) return try x.look(open, saved, false, false, false);
                return try x.capture(open, saved, try x.groupName('>', open));
            },
            '\'' => return try x.capture(open, saved, try x.groupName('\'', open)),
            'P' => {
                if (p.eat('<')) return try x.capture(open, saved, try x.groupName('>', open));
                if (p.eat('=')) return .{ .node = try x.backrefNode(0, try x.groupName(')', open), open) };
                if (p.eat('>')) return .{ .node = try x.callNode(0, try x.groupName(')', open), open) };
                return p.fail(error.InvalidPattern, open, "unrecognized character after (?P");
            },
            '&' => return .{ .node = try x.callNode(0, try x.groupName(')', open), open) },
            'R' => {
                try x.closeGroup(open);
                return .{ .node = try x.callNode(0, "", open) };
            },
            '0'...'9', '+' => {
                p.pos -= 1;
                return .{ .node = try x.refCall(try x.reference(')', open), open) };
            },
            '-' => {
                p.pos -= 1;
                if (p.pos + 1 < p.src.len and std.ascii.isDigit(p.src[p.pos + 1]))
                    return .{ .node = try x.refCall(try x.reference(')', open), open) };
                return x.options(open, saved);
            },
            '|' => return try x.branchReset(open, saved),
            '(' => return try x.conditional(open, saved),
            // A callout: there is nothing to call.
            'C' => {
                while (p.peek()) |d| : (p.pos += 1) if (d == ')') break;
                try x.closeGroup(open);
                return null;
            },
            else => {
                p.pos -= 1;
                return x.options(open, saved);
            },
        }
    }

    /// `(?imnsxxJUr-...)`, `(?^...)`, `(?a..)` and the `(?...:` form.
    fn options(x: *Pcre, open: usize, saved: parse.Flags) Error!?Atom {
        const p = x.p;
        var on = true;
        var f = p.flags;
        var hat = false;
        if (p.eat('^')) {
            hat = true;
            f.ignore_case = false;
            f.line_anchors = false;
            f.no_capture = false;
            f.dot_all = false;
            f.extended = false;
            f.extended_more = false;
            f.restrict_case = false;
        }
        while (true) {
            const c = p.peek() orelse return p.fail(error.InvalidPattern, open, "missing closing parenthesis");
            p.pos += 1;
            switch (c) {
                '-' => {
                    if (hat or !on) return p.fail(error.InvalidPattern, p.pos - 1, "invalid hyphen in option setting");
                    on = false;
                },
                'i' => f.ignore_case = on,
                'm' => f.line_anchors = on,
                's' => f.dot_all = on,
                'n' => f.no_capture = on,
                'x' => {
                    f.extended = on;
                    f.extended_more = p.eat('x') and on;
                },
                'J' => f.dupnames = on,
                'U' => f.swap_greed = on,
                'r' => f.restrict_case = on,
                'a' => switch (p.peek() orelse 0) {
                    'D' => {
                        f.ascii_d = on;
                        p.pos += 1;
                    },
                    'T' => {
                        f.ascii_posix_digit = on;
                        p.pos += 1;
                    },
                    'S' => {
                        f.ascii_s = on;
                        p.pos += 1;
                    },
                    'W' => {
                        f.ascii_w = on;
                        p.pos += 1;
                    },
                    'P' => {
                        f.ascii_posix = on;
                        f.ascii_posix_digit = on;
                        p.pos += 1;
                    },
                    else => {
                        f.ascii_d = on;
                        f.ascii_s = on;
                        f.ascii_w = on;
                        f.ascii_posix = on;
                        f.ascii_posix_digit = on;
                    },
                },
                ')' => {
                    p.flags = f;
                    return null;
                },
                ':' => {
                    p.flags = f;
                    return .{ .node = try x.grouped(try x.body(open, saved)) };
                },
                else => return p.fail(error.InvalidPattern, p.pos - 1, "unrecognized character after (? or (?-"),
            }
        }
    }

    fn branchReset(x: *Pcre, open: usize, saved: parse.Flags) Error!Atom {
        const p = x.p;
        try p.enter();
        defer p.leave();
        const start = p.group_count;
        var high = start;
        var alts: std.ArrayList(*const Node) = .empty;
        while (true) {
            p.group_count = start;
            try alts.append(p.arena, try x.concat());
            high = @max(high, p.group_count);
            if (!p.eat('|')) break;
        }
        try x.closeGroup(open);
        p.group_count = high;
        p.flags = saved;
        const sub = if (alts.items.len == 1) alts.items[0] else try p.node(.{ .alt = alts.items });
        return .{ .node = try x.grouped(sub) };
    }

    /// Cursor past `(?(`.
    fn conditional(x: *Pcre, open: usize, saved: parse.Flags) Error!Atom {
        const p = x.p;
        const n = try p.arena.create(Node);
        const empty = try p.node(.empty);
        n.* = .{ .cond = .{ .when = .never, .yes = empty, .no = empty } };
        var negated = false;
        var define = false;
        const at = p.pos;
        const c = p.peek() orelse return p.fail(error.InvalidPattern, open, "missing closing parenthesis");
        if (c == '?' or c == '*') {
            // An assertion: put the cursor back on its '('.
            p.pos -= 1;
            const bad = "assertion expected after (?( or (?(?C)";
            const found = (try x.group()) orelse return p.fail(error.InvalidPattern, at, bad);
            if (found.node.* != .look or !found.node.look.atomic) return p.fail(error.InvalidPattern, at, bad);
            var l = found.node.look;
            // A negative condition is the positive one with the branches swapped.
            negated = l.negate;
            l.negate = false;
            n.cond.when = .{ .look = try p.node(.{ .look = l }) };
        } else if (c == '<' or c == '\'') {
            p.pos += 1;
            const name = try x.groupName(if (c == '<') '>' else '\'', at);
            try x.closeGroup(open);
            try x.fixups.append(p.arena, .{ .node = n, .name = name, .pos = at, .what = .cond });
        } else if (std.ascii.isDigit(c) or c == '+' or c == '-') {
            switch (try x.reference(')', at)) {
                .number => |v| {
                    if (v == 0) return x.noGroup(at);
                    try x.fixups.append(p.arena, .{ .node = n, .number = v, .pos = at, .what = .cond });
                },
                .name => return p.fail(error.InvalidPattern, at, "malformed condition"),
            }
        } else if (p.startsWith("DEFINE)")) {
            p.pos += "DEFINE)".len;
            define = true;
        } else if (p.startsWith("VERSION")) {
            p.pos += "VERSION".len;
            const greater = p.eat('>');
            const equal = p.eat('=');
            const major = p.number();
            var minor: u32 = 0;
            if (p.eat('.')) minor = p.number() orelse 0;
            if (!equal or major == null) return p.fail(error.InvalidPattern, at, "syntax error or number too big in (?(VERSION condition");
            try x.closeGroup(open);
            // The release whose documentation this follows.
            const holds = if (greater) major.? < 10 or (major.? == 10 and minor <= 46) else major.? == 10 and minor == 46;
            if (holds) n.cond.when = .always;
        } else if (p.startsWith("R&")) {
            p.pos += 2;
            const name = try x.groupName(')', at);
            try x.fixups.append(p.arena, .{ .node = n, .name = name, .pos = at, .what = .cond_recursion });
        } else {
            const name = try x.groupName(')', at);
            try x.fixups.append(p.arena, .{ .node = n, .name = name, .pos = at, .what = .cond_bare });
        }
        try p.enter();
        defer p.leave();
        var yes = try x.concat();
        var no = empty;
        if (p.eat('|')) {
            if (define) return p.fail(error.InvalidPattern, open, "DEFINE subpattern contains more than one branch");
            no = try x.concat();
            if (p.peek() == '|') return p.fail(error.InvalidPattern, open, "conditional subpattern contains more than two branches");
        }
        try x.closeGroup(open);
        p.flags = saved;
        if (negated) std.mem.swap(*const Node, &yes, &no);
        // DEFINE stays `.never`: its body is there to be called, not run.
        n.cond.yes = yes;
        n.cond.no = no;
        return .{ .node = n };
    }

    /// `(*...`: verbs and the spelled-out group names. Cursor past `(*`.
    fn starItem(x: *Pcre, open: usize, saved: parse.Flags) Error!Atom {
        const p = x.p;
        const unknown = "(*VERB) not recognized or malformed";
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) {
            if (!(std.ascii.isAlphabetic(c) or c == '_')) break;
        }
        const word = p.src[start..p.pos];

        // Assertions and groups: a lower-case name, then ':'.
        const Alpha = enum {
            atomic,
            pla,
            positive_lookahead,
            nla,
            negative_lookahead,
            plb,
            positive_lookbehind,
            nlb,
            negative_lookbehind,
            napla,
            non_atomic_positive_lookahead,
            naplb,
            non_atomic_positive_lookbehind,
            sr,
            script_run,
            asr,
            atomic_script_run,
            scs,
            scan_substring,
        };
        if (std.meta.stringToEnum(Alpha, word)) |a| {
            if (!p.eat(':')) return p.fail(error.InvalidPattern, open, unknown);
            return switch (a) {
                .atomic => .{ .node = try p.node(.{ .atomic = try x.body(open, saved) }) },
                .pla, .positive_lookahead => x.look(open, saved, true, false, true),
                .nla, .negative_lookahead => x.look(open, saved, true, true, true),
                .plb, .positive_lookbehind => x.look(open, saved, false, false, true),
                .nlb, .negative_lookbehind => x.look(open, saved, false, true, true),
                .napla, .non_atomic_positive_lookahead => x.look(open, saved, true, false, false),
                .naplb, .non_atomic_positive_lookbehind => x.look(open, saved, false, false, false),
                .sr, .script_run => .{ .node = try p.node(.{ .script_run = try x.body(open, saved) }) },
                // The atomic group is inside the script run.
                .asr, .atomic_script_run => .{ .node = try p.node(.{ .script_run = try p.node(.{ .atomic = try x.body(open, saved) }) }) },
                .scs, .scan_substring => x.scanSubstring(open, saved),
            };
        }

        const Verb = enum { ACCEPT, F, FAIL, COMMIT, PRUNE, SKIP, THEN, MARK };
        const verb: Verb = if (word.len == 0) .MARK else std.meta.stringToEnum(Verb, word) orelse
            return p.fail(error.InvalidPattern, open, unknown);
        var name: []const u8 = "";
        if (p.eat(':')) {
            const s = p.pos;
            while (p.peek()) |c| : (p.pos += 1) if (c == ')') break;
            name = p.src[s..p.pos];
            if (name.len > 255) return p.fail(error.InvalidPattern, s, "name is too long in (*MARK), (*PRUNE), (*SKIP), or (*THEN)");
        }
        if (!p.eat(')')) return p.fail(error.InvalidPattern, open, unknown);
        if (verb == .MARK and name.len == 0) return p.fail(error.InvalidPattern, open, "(*MARK) must have an argument");
        const node: *const Node = switch (verb) {
            .F, .FAIL => try p.node(.{ .set = .{} }),
            .MARK => try p.node(.{ .verb = .{ .kind = .mark, .name = name } }),
            .COMMIT => try p.node(.{ .verb = .{ .kind = .commit } }),
            .PRUNE => try p.node(.{ .verb = .{ .kind = .prune } }),
            .THEN => try p.node(.{ .verb = .{ .kind = .then } }),
            // Only the names of (*MARK) are searched for.
            .SKIP => try p.node(.{ .verb = .{ .kind = .skip, .name = name } }),
            .ACCEPT => blk: {
                // The groups that are open here, inside this assertion.
                const inside = x.open.items[x.look_base..];
                const list = try p.arena.alloc(u32, inside.len);
                for (list, 0..) |*g, i| g.* = inside[inside.len - 1 - i];
                break :blk try p.node(.{ .verb = .{ .kind = .accept, .groups = list } });
            },
        };
        // Only ACCEPT may be repeated.
        return .{ .node = node, .kind = if (verb == .ACCEPT) .item else .none };
    }
};
