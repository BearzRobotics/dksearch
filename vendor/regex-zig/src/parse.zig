// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Parser for the Perl-style syntax family. Five dialects share one parser:
//!
//!   * .perl       — Perl/PCRE flavour: `^`/`$` match at text boundaries unless
//!                   (?m); (?s) lets `.` match '\n'; `\h` is horizontal space.
//!   * .oniguruma  — Oniguruma "Ruby" flavour as used by Sublime syntaxes:
//!                   `^`/`$` are always line anchors; (?m) lets `.` match '\n';
//!                   `\h` is a hex digit.
//!   * .posix_ere  — POSIX extended expressions with the GNU `\w \W \s \S \b \B`
//!                   and back-references: `.` matches '\n', `^`/`$` are text
//!                   anchors, a quantifier may follow a quantifier (`a*?` is
//!                   `(a*)?`, never lazy), `(?` has no meaning, a backslash in
//!                   a bracket expression is a literal, and any other escape
//!                   stands for the character itself. Matching is
//!                   leftmost-longest (decided by the engines).
//!   * .rust       — the syntax of Rust's `regex` crate (as used by ripgrep):
//!                   Perl-like groups, flags (i m s x U u) and escapes, `$` is
//!                   the end of the text, and set operations in classes
//!                   (`[a-z&&[^aeiou]]`, `--`, `~~`). No back-references,
//!                   look-around, atomic groups, possessive quantifiers, `\Z`
//!                   or `\G`: those are errors, so nothing in this syntax needs
//!                   the backtracker.
//!   * .posix_bre  — POSIX basic expressions with the GNU extensions: `\( \)`
//!                   groups, `\{m,n\}` intervals, `\+ \? \|`, `*` literal at the
//!                   start of an expression or group, `^` and `$` anchors only
//!                   where POSIX allows (otherwise literal), and the same GNU
//!                   escapes as the ERE (`\w \s \b \< \> \` \'` and
//!                   back-references).
//!
//! By default matching is byte-based: a pattern byte >= 0x80 is a literal byte,
//! and `.` and negated classes consume one byte. With `utf8` set the pattern
//! must be valid UTF-8 and literals, `.`, classes, negation and `\x{...}`
//! work on Unicode scalar values (docs/decisions/0001-utf8-matching.md).
//! In that mode \p{..}, \w, \d, \s, the common POSIX classes and (?i) use
//! the Unicode tables (unless built with -Dunicode_tables=false); \p{..} without `utf8` is reported as unsupported rather
//! than ignored (SPEC §5).

const std = @import("std");
const ast = @import("ast.zig");
const ByteSet = @import("byteset.zig").ByteSet;
const ucp = @import("utf8.zig");
const unicode = @import("unicode.zig");
const pcre = @import("pcre.zig");

const Node = ast.Node;

pub const Dialect = enum { perl, oniguruma, posix_ere, posix_bre, rust, pcre };

/// `.pcre` only: what a match must take in besides the pattern, as `grep -w`
/// and `grep -x` need. With `.word` the `(*UTF)` family of start settings is
/// refused, as `grep -P -w` refuses it.
pub const Whole = enum { none, word, line };

/// What a caller of the `.pcre` parser chooses.
pub const PcreOptions = struct {
    /// `$` outside multiline mode matches only at the very end.
    dollar_endonly: bool = false,
    /// `\d` and `\D` are ASCII even with UCP, until `(?-aD)`, as in
    /// `grep -P`.
    ascii_digits: bool = false,
    whole: Whole = .none,
};

/// What a `.pcre` pattern asks of the compiler beyond its tree.
pub const PcreInfo = struct {
    /// UTF mode and Unicode properties, from the caller or (*UTF) / (*UCP).
    utf8: bool = false,
    ucp: bool = false,
    not_empty: bool = false,
    not_empty_at_start: bool = false,
    no_start_opt: bool = false,
    match_limit: ?u32 = null,
    /// The first definition of each capture group, for subroutine calls.
    group_nodes: []const ?*const Node = &.{},
};

pub const Limits = struct {
    max_pattern_len: usize = 64 * 1024,
    /// Levels of groups, classes and quantifiers along any branch. Parsing and
    /// compiling recurse once or a few times per level, so lower this for
    /// threads with very small stacks (a Debug build needs about 1 MiB for the
    /// default).
    max_depth: u32 = 200,
    max_repeat: u32 = 1000,
    max_program_len: usize = 100_000,
    /// Bytes of capture slots the Pike VM may reserve in each Searcher. The
    /// need grows with (instructions that can hold a thread) x (groups).
    /// A pattern that needs more is refused at compile time.
    max_capture_bytes: usize = 64 * 1024 * 1024,
    /// Backtracking steps allowed per find call: one per instruction, plus
    /// one for every 32 bytes a back-reference compares.
    max_steps: u64 = 10_000_000,
    /// Backtrack-stack frames allowed.
    max_stack: usize = 4 * 1024 * 1024,
    /// Bytes of states and transitions the lazy DFA may cache per direction.
    /// When full the cache is cleared; if that keeps happening the search
    /// falls back to the Pike VM.
    max_dfa_cache: usize = 2 * 1024 * 1024,
};

pub const Error = error{
    OutOfMemory,
    /// The pattern is malformed. See the Diagnostic for what and where.
    InvalidPattern,
    /// Valid in some engines but not implemented here. See the Diagnostic.
    Unsupported,
    /// A configured Limits value was exceeded.
    LimitExceeded,
};

/// Describes the first problem found. `message` is a static string.
pub const Diagnostic = struct {
    /// What sort of problem it is. Unlike `message`, whose wording may change
    /// between releases, this is for programs to act on.
    pub const Kind = enum {
        /// The pattern is malformed (also: not valid UTF-8).
        syntax,
        back_reference,
        look_behind,
        /// A `(?...)` group the dialect does not have (look-ahead, atomic).
        group_construct,
        /// Some other feature that is not implemented.
        unsupported,
        /// A `Limits` value was exceeded.
        limit,
    };
    kind: Kind = .syntax,
    pos: usize = 0,
    message: []const u8 = "",
    /// For a set of patterns: which one the problem is in, or the number of
    /// patterns when it is the set as a whole.
    pattern: usize = 0,
};

pub const Name = struct { name: []const u8, index: u32 };

/// The `m`, `s` and `x` flags in force where the pattern starts.
pub const StartFlags = struct { multi_line: bool = false, dot_all: bool = false, extended: bool = false };

pub const Parsed = struct {
    root: *const Node,
    group_count: u32,
    names: []const Name,
    pcre: ?PcreInfo = null,
};

pub const Flags = struct {
    ignore_case: bool = false,
    /// ^ and $ are line anchors (always on for .oniguruma).
    line_anchors: bool = false,
    dot_all: bool = false,
    extended: bool = false,
    /// (?U): `*` is lazy and `*?` greedy (Rust and pcre dialects).
    swap_greed: bool = false,
    // .pcre only:
    extended_more: bool = false,
    no_capture: bool = false,
    dupnames: bool = false,
    ascii_d: bool = false,
    ascii_s: bool = false,
    ascii_w: bool = false,
    ascii_posix: bool = false,
    /// (?aT): [:digit:] and [:xdigit:].
    ascii_posix_digit: bool = false,
    /// (?r): no case partners between ASCII and the rest.
    restrict_case: bool = false,
    /// (*TURKISH_CASING): i pairs with dotted I, I with dotless i.
    turkish_case: bool = false,
};

/// Hashes a list of ranges by value (`CpRange` has padding bits, so its raw
/// bytes cannot be hashed).
const RangesContext = struct {
    pub fn hash(_: RangesContext, key: []const ucp.CpRange) u64 {
        var h = std.hash.Wyhash.init(0);
        for (key) |r| h.update(std.mem.asBytes(&[2]u32{ r.lo, r.hi }));
        return h.final();
    }
    pub fn eql(_: RangesContext, a: []const ucp.CpRange, b: []const ucp.CpRange) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (x.lo != y.lo or x.hi != y.hi) return false;
        return true;
    }
};

pub const Parser = struct {
    /// Holds the tree: lives until compilation is done.
    arena: std.mem.Allocator,
    /// Holds a character class while it is built; reset when its node is made.
    /// A Unicode class goes through several copies of large range lists.
    scratch: std.mem.Allocator,
    scratch_state: *std.heap.ArenaAllocator,
    /// One node per distinct set of ranges, so a repeated `\w` costs its
    /// ranges once, here and in the compiled program.
    cp_nodes: std.HashMapUnmanaged([]const ucp.CpRange, *const Node, RangesContext, std.hash_map.default_max_load_percentage) = .empty,
    src: []const u8,
    pos: usize = 0,
    dialect: Dialect,
    utf8: bool,
    /// Classes and case folding follow Unicode (only ever set with `utf8`).
    unicode_mode: bool,
    limits: Limits,
    flags: Flags,
    depth: u32 = 0,
    /// The greatest depth reached since it was last reset: how tall the subtree
    /// just parsed is, which a quantifier on it adds to.
    deepest: u32 = 0,
    /// Groups the cursor is inside.
    open_groups: u32 = 0,
    group_count: u32 = 0,
    names: std.ArrayList(Name) = .empty,
    max_backref: u32 = 0,
    backref_pos: usize = 0,
    diag: *Diagnostic,

    fn posix(p: *const Parser) bool {
        return p.dialect == .posix_ere or p.dialect == .posix_bre;
    }

    /// The alternation operator: `|`, or `\|` in a basic expression.
    fn atAltBar(p: *Parser) bool {
        return if (p.dialect == .posix_bre) p.startsWith("\\|") else p.peek() == '|';
    }

    fn eatAltBar(p: *Parser) bool {
        if (!p.atAltBar()) return false;
        p.pos += if (p.dialect == .posix_bre) 2 else 1;
        return true;
    }

    /// The end of a group: `)`, or `\)` in a basic expression.
    fn atGroupClose(p: *Parser) bool {
        // In an extended expression a ')' with no group open is a literal.
        if (p.dialect == .posix_ere and p.open_groups == 0) return false;
        return if (p.dialect == .posix_bre) p.startsWith("\\)") else p.peek() == ')';
    }

    fn eatGroupClose(p: *Parser) bool {
        if (!p.atGroupClose()) return false;
        p.pos += if (p.dialect == .posix_bre) 2 else 1;
        return true;
    }

    pub fn fail(p: *Parser, err: Error, pos: usize, msg: []const u8) Error {
        p.diag.* = .{ .pos = pos, .message = msg, .kind = switch (err) {
            error.Unsupported => .unsupported,
            error.LimitExceeded => .limit,
            else => .syntax,
        } };
        return err;
    }

    /// `fail` with a kind that says more than the error does.
    fn failKind(p: *Parser, kind: Diagnostic.Kind, pos: usize, msg: []const u8) Error {
        const e = p.fail(error.Unsupported, pos, msg);
        p.diag.kind = kind;
        return e;
    }

    pub fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    pub fn eat(p: *Parser, c: u8) bool {
        if (p.peek() == c) {
            p.pos += 1;
            return true;
        }
        return false;
    }

    pub fn startsWith(p: *Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }

    pub fn node(p: *Parser, n: Node) Error!*const Node {
        const ptr = try p.arena.create(Node);
        ptr.* = n;
        return ptr;
    }

    pub fn enter(p: *Parser) Error!void {
        p.depth += 1;
        p.deepest = @max(p.deepest, p.depth);
        if (p.depth > p.limits.max_depth)
            return p.fail(error.LimitExceeded, p.pos, "pattern nesting too deep");
    }

    pub fn leave(p: *Parser) void {
        p.depth -= 1;
    }

    // ---- literals and classes -----------------------------------------------

    /// A character class under construction. In byte mode `bytes` holds any
    /// byte. In utf8 mode `bytes` holds only ASCII and `ranges` the scalar
    /// values >= 0x80.
    pub const Class = struct {
        bytes: ByteSet = .{},
        ranges: std.ArrayList(ucp.CpRange) = .empty,
    };

    /// The scalar value starting at `i` and its length. The pattern was
    /// validated as UTF-8 up front, so decoding cannot fail.
    pub fn decodeAt(p: *Parser, i: usize) struct { cp: u21, len: u3 } {
        const len = std.unicode.utf8ByteSequenceLength(p.src[i]) catch unreachable;
        const cp = std.unicode.utf8Decode(p.src[i..][0..len]) catch unreachable;
        return .{ .cp = cp, .len = len };
    }

    /// A literal scalar value. Outside utf8 mode `cp` is always a byte.
    pub fn literalCp(p: *Parser, cp: u21) Error!*const Node {
        if (p.flags.ignore_case and p.unicode_mode and unicode.enabled and (unicode.orbit(cp) != null or p.flags.turkish_case)) {
            // Case-insensitive: the character and its case variants.
            var cls: Class = .{};
            try p.classAddCp(&cls, cp);
            try p.classFoldCase(&cls);
            return p.classNode(&cls);
        }
        if (!p.utf8 or cp < 0x80) return p.literal(@intCast(cp));
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        const items = try p.arena.alloc(*const Node, n);
        for (items, buf[0..n]) |*it, b| it.* = try p.node(.{ .byte = b });
        // A concat is a single atom, so a following quantifier repeats the
        // whole character.
        return p.node(.{ .concat = items });
    }

    /// The literal character at `i` (one byte, or one scalar in utf8 mode).
    fn literalChar(p: *Parser, i: usize) Error!struct { node: *const Node, len: usize } {
        const c = p.src[i];
        if (p.utf8 and c >= 0x80) {
            const d = p.decodeAt(i);
            return .{ .node = try p.literalCp(d.cp), .len = d.len };
        }
        return .{ .node = if (p.utf8) try p.literalCp(c) else try p.literal(c), .len = 1 };
    }

    pub fn classAddRange(p: *Parser, cls: *Class, lo: u21, hi: u21) Error!void {
        if (!p.utf8) {
            cls.bytes.addRange(@intCast(lo), @intCast(hi));
            return;
        }
        if (lo < 0x80) cls.bytes.addRange(@intCast(lo), @intCast(@min(hi, 0x7f)));
        if (hi >= 0x80) try cls.ranges.append(p.scratch, .{ .lo = @max(lo, 0x80), .hi = hi });
    }

    pub fn classAddCp(p: *Parser, cls: *Class, cp: u21) Error!void {
        try p.classAddRange(cls, cp, cp);
    }

    pub fn classUnion(p: *Parser, cls: *Class, other: Class) Error!void {
        cls.bytes.unionWith(other.bytes);
        try cls.ranges.appendSlice(p.scratch, other.ranges.items);
    }

    /// Complement. In utf8 mode this is over the scalar values, so `[^a]`
    /// contains every non-ASCII character.
    pub fn classInvert(p: *Parser, cls: *Class) Error!void {
        cls.bytes.invert();
        if (!p.utf8) return;
        var ascii: ByteSet = .{};
        ascii.addRange(0, 0x7f);
        cls.bytes.intersectWith(ascii);
        try ucp.normalize(p.scratch, &cls.ranges);
        try ucp.complementFrom(p.scratch, &cls.ranges, 0x80);
    }

    /// A class from a set of ASCII bytes (all the built-in classes are ASCII).
    fn classFromSet(p: *Parser, s: ByteSet, negate: bool) Error!Class {
        var cls: Class = .{ .bytes = s };
        if (negate) try p.classInvert(&cls);
        return cls;
    }

    /// Adds every scalar value in `table`, or every one outside it.
    fn classAddTable(p: *Parser, cls: *Class, table: unicode.Table, negate: bool) Error!void {
        var list: std.ArrayList(ucp.CpRange) = .empty;
        try unicode.appendRanges(p.scratch, &list, table);
        if (negate) try ucp.complementFrom(p.scratch, &list, 0);
        for (list.items) |r| try p.classAddRange(cls, r.lo, r.hi);
    }

    /// `\p{Name}`, `\pL`, `\p{^Name}` and the `\P` forms; the cursor is just
    /// past the `p` or `P`.
    fn propertyClass(p: *Parser, negated: bool, at: usize) Error!Class {
        if (!p.utf8) return p.fail(error.Unsupported, at, "Unicode property \\p{...} needs utf8 mode");
        if (!unicode.enabled) return p.fail(error.Unsupported, at, "Unicode property \\p{...}: built without -Dunicode_tables");
        var neg = negated;
        var name: []const u8 = undefined;
        if (p.eat('{')) {
            const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, '}') orelse
                return p.fail(error.InvalidPattern, at, "unterminated \\p{...}");
            name = p.src[p.pos..close];
            p.pos = close + 1;
            if (name.len > 0 and name[0] == '^') {
                neg = !neg;
                name = name[1..];
            }
        } else {
            if (p.pos >= p.src.len) return p.fail(error.InvalidPattern, at, "\\p needs a property name");
            name = p.src[p.pos..][0..1];
            p.pos += 1;
        }
        const table = unicode.lookupProperty(name) orelse
            return p.fail(error.InvalidPattern, at, "unknown or unsupported Unicode property");
        var cls: Class = .{};
        try p.classAddTable(&cls, table, neg);
        return cls;
    }

    /// Adds the case variants of every member of `cls`. In Unicode mode with the
    /// Unicode tables this is simple case folding (so `k` brings in KELVIN
    /// SIGN); otherwise only ASCII letters are folded. Full folding, where one
    /// character folds to several (ß to ss), is not supported.
    pub fn classFoldCase(p: *Parser, cls: *Class) Error!void {
        if (!p.unicode_mode or !unicode.enabled) {
            cls.bytes.addAsciiCaseCounterparts();
            return;
        }
        try ucp.normalize(p.scratch, &cls.ranges);
        // Collect first: adding while scanning would unsort `ranges`.
        var additions: std.ArrayList(u21) = .empty;
        // Turkish casing: two pairs of their own, apart from the other rows.
        const turkish = [_][2]u21{ .{ 'i', 0x130 }, .{ 'I', 0x131 } };
        if (p.flags.turkish_case) for (turkish) |pair| {
            const ascii: u8 = @intCast(pair[0]);
            if (cls.bytes.has(ascii) or ucp.containsRange(cls.ranges.items, pair[1])) try additions.appendSlice(p.scratch, &pair);
        };
        for (0..unicode.orbitCount()) |r| {
            const row = unicode.orbitRow(r);
            if (p.flags.turkish_case and (row[0] == 'I' or row[0] == 'i')) continue;
            var ascii = false;
            var other = false;
            for (row) |cp| {
                if (cp < 0x80) ascii = ascii or cls.bytes.has(@intCast(cp)) else other = other or ucp.containsRange(cls.ranges.items, cp);
            }
            if (p.flags.restrict_case) {
                // ASCII and non-ASCII members of a row do not bring each other in.
                for (row) |cp| {
                    if (if (cp < 0x80) ascii else other) try additions.append(p.scratch, cp);
                }
            } else if (ascii or other) try additions.appendSlice(p.scratch, row);
        }
        // A byte-mode class (only .pcre folds one by Unicode) holds no more.
        for (additions.items) |cp| {
            if (p.utf8 or cp <= 0xFF) try p.classAddCp(cls, cp);
        }
    }

    /// The node for a finished class. Ends the class: nothing built in
    /// `scratch` may be used after this.
    pub fn classNode(p: *Parser, cls: *Class) Error!*const Node {
        defer _ = p.scratch_state.reset(.retain_capacity);
        if (!p.utf8) return p.node(.{ .set = cls.bytes });
        try ucp.normalize(p.scratch, &cls.ranges);
        // A class with no non-ASCII member stays a plain byte set.
        if (cls.ranges.items.len == 0) return p.node(.{ .set = cls.bytes });
        var all: std.ArrayList(ucp.CpRange) = .empty;
        var c: u8 = 0;
        while (c < 0x80) {
            if (!cls.bytes.has(c)) {
                c += 1;
                continue;
            }
            const start = c;
            while (c < 0x80 and cls.bytes.has(c)) c += 1;
            try all.append(p.scratch, .{ .lo = start, .hi = c - 1 });
        }
        try all.appendSlice(p.scratch, cls.ranges.items);
        if (p.cp_nodes.get(all.items)) |known| return known;
        const ranges = try p.arena.dupe(ucp.CpRange, all.items);
        const made = try p.node(.{ .cp_set = ranges });
        try p.cp_nodes.put(p.arena, ranges, made);
        return made;
    }

    // alt := concat ('|' concat)*
    fn parseAlt(p: *Parser) Error!*const Node {
        try p.enter();
        defer p.leave();
        const first = try p.parseConcat();
        if (!p.atAltBar()) return first;
        var alts: std.ArrayList(*const Node) = .empty;
        try alts.append(p.arena, first);
        while (p.eatAltBar()) try alts.append(p.arena, try p.parseConcat());
        return p.node(.{ .alt = alts.items });
    }

    fn parseConcat(p: *Parser) Error!*const Node {
        var items: std.ArrayList(*const Node) = .empty;
        while (true) {
            p.skipExtended();
            const c = p.peek() orelse break;
            _ = c;
            if (p.atAltBar() or p.atGroupClose()) break;
            if (!p.posix() and p.dialect != .rust and p.startsWith("\\Q")) {
                // \Q...\E: literal text. A following quantifier binds to the
                // last character only, as in Perl.
                p.pos += 2;
                const body_start = p.pos;
                const end = std.mem.indexOfPos(u8, p.src, body_start, "\\E") orelse p.src.len;
                p.pos = if (end == p.src.len) end else end + 2;
                if (end == body_start) continue;
                var i = body_start;
                while (i < end) {
                    const r = try p.literalChar(i);
                    i += r.len;
                    try items.append(p.arena, if (i == end) try p.parseQuantifiers(r.node) else r.node);
                }
                continue;
            }
            const outer_deepest = p.deepest;
            defer p.deepest = @max(p.deepest, outer_deepest);
            p.deepest = p.depth;
            const atom = (try p.parseAtom(items.items.len == 0)) orelse continue;
            // In a basic expression an anchor cannot be repeated: a `*` after
            // `^` is a literal star.
            if (p.dialect == .posix_bre and atom.* == .assertion) {
                try items.append(p.arena, atom);
                continue;
            }
            try items.append(p.arena, try p.parseQuantifiers(atom));
        }
        return switch (items.items.len) {
            0 => p.node(.empty),
            1 => items.items[0],
            else => p.node(.{ .concat = items.items }),
        };
    }

    /// In extended mode, skip whitespace and `# comment` lines.
    fn skipExtended(p: *Parser) void {
        if (!p.flags.extended) return;
        while (p.peek()) |c| {
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c) {
                p.pos += 1;
            } else if (c == '#') {
                while (p.peek()) |d| : (p.pos += 1) if (d == '\n') break;
            } else break;
        }
    }

    const Quant = struct { min: u32, max: ?u32, braces: bool };

    /// Parses a quantifier at the cursor, or returns null leaving the cursor
    /// untouched (a `{` that is not a valid quantifier is a literal).
    fn tryQuantifier(p: *Parser) Error!?Quant {
        if (p.dialect == .posix_bre) return p.tryBreQuantifier();
        const c = p.peek() orelse return null;
        switch (c) {
            '*' => {
                p.pos += 1;
                return .{ .min = 0, .max = null, .braces = false };
            },
            '+' => {
                p.pos += 1;
                return .{ .min = 1, .max = null, .braces = false };
            },
            '?' => {
                p.pos += 1;
                return .{ .min = 0, .max = 1, .braces = false };
            },
            '{' => {
                const save = p.pos;
                p.pos += 1;
                const lo = p.boundNumber();
                var hi: ?u32 = lo;
                var has_comma = false;
                if (p.eat(',')) {
                    has_comma = true;
                    hi = p.boundNumber();
                }
                const closed = p.eat('}');
                // `{,n}` is `{0,n}`; GNU also reads `{,}` as `*`.
                const open_lower = switch (p.dialect) {
                    .perl, .oniguruma, .pcre => has_comma and hi != null,
                    .posix_ere => has_comma,
                    .posix_bre, .rust => false,
                };
                const valid = closed and (lo != null or open_lower);
                if (!valid) {
                    // The Rust syntax has no literal '{'.
                    if (p.dialect == .rust)
                        return p.fail(error.InvalidPattern, save, "invalid repetition; write \\{ for a literal brace");
                    p.pos = save;
                    return null;
                }
                const min = lo orelse 0;
                const max: ?u32 = if (has_comma) hi else min;
                if (max) |m| if (m < min)
                    return p.fail(error.InvalidPattern, save, "repeat range is reversed");
                if (min > p.limits.max_repeat or (max orelse 0) > p.limits.max_repeat)
                    return p.fail(error.LimitExceeded, save, "repeat count too large");
                return .{ .min = min, .max = max, .braces = true };
            },
            else => return null,
        }
    }

    /// `*`, `\+`, `\?` and `\{m,n\}` in a basic expression.
    fn tryBreQuantifier(p: *Parser) Error!?Quant {
        if (p.eat('*')) return .{ .min = 0, .max = null, .braces = false };
        if (p.startsWith("\\+")) {
            p.pos += 2;
            return .{ .min = 1, .max = null, .braces = false };
        }
        if (p.startsWith("\\?")) {
            p.pos += 2;
            return .{ .min = 0, .max = 1, .braces = false };
        }
        if (!p.startsWith("\\{")) return null;
        const save = p.pos;
        p.pos += 2;
        const lo = p.number();
        var hi: ?u32 = lo;
        var has_comma = false;
        if (p.eat(',')) {
            has_comma = true;
            hi = p.number();
        }
        if (!p.startsWith("\\}")) return p.fail(error.InvalidPattern, save, "unterminated or malformed \\{...\\}");
        p.pos += 2;
        if (lo == null and !has_comma)
            return p.fail(error.InvalidPattern, save, "malformed \\{...\\}");
        const min = lo orelse 0;
        const max: ?u32 = if (has_comma) hi else min;
        if (max) |m| if (m < min) return p.fail(error.InvalidPattern, save, "repeat range is reversed");
        if (min > p.limits.max_repeat or (max orelse 0) > p.limits.max_repeat)
            return p.fail(error.LimitExceeded, save, "repeat count too large");
        return .{ .min = min, .max = max, .braces = true };
    }

    /// A number inside `{...}`. Rust's extended mode allows space around it.
    fn boundNumber(p: *Parser) ?u32 {
        if (p.dialect == .rust) p.skipExtended();
        const n = p.number();
        if (p.dialect == .rust) p.skipExtended();
        return n;
    }

    pub fn number(p: *Parser) ?u32 {
        const start = p.pos;
        var v: u64 = 0;
        while (p.peek()) |c| : (p.pos += 1) {
            if (c < '0' or c > '9') break;
            v = @min(v * 10 + (c - '0'), std.math.maxInt(u32));
        }
        return if (p.pos == start) null else @intCast(v);
    }

    /// Skips what may stand between an atom and its quantifier: `(?#...)`
    /// comments in the Perl family, and extended-mode space.
    fn skipBeforeQuantifier(p: *Parser) void {
        while (true) {
            p.skipExtended();
            if (p.dialect != .perl and p.dialect != .oniguruma) return;
            if (!p.startsWith("(?#")) return;
            // An unterminated comment is left for parseGroup to report.
            const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, ')') orelse return;
            p.pos = close + 1;
        }
    }

    fn parseQuantifiers(p: *Parser, atom: *const Node) Error!*const Node {
        var cur = atom;
        var count: u32 = 0;
        // The levels already inside the atom. (After a \Q..\E literal this
        // can include an earlier sibling, which only errs on the strict side.)
        const height = p.deepest -| p.depth;
        while (true) {
            p.skipBeforeQuantifier();
            const qpos = p.pos;
            const q = (try p.tryQuantifier()) orelse break;
            if (count > 0 and (p.dialect == .perl or p.dialect == .rust))
                return p.fail(error.InvalidPattern, qpos, "nested quantifier");
            // A comment may also separate a quantifier from its `?` or `+`.
            p.skipBeforeQuantifier();
            var greed: ast.Greed = .greedy;
            if (p.posix()) {
                // No lazy or possessive forms: a following `?` or `+` is
                // another quantifier, read on the next turn of the loop.
            } else if (p.eat('?')) {
                greed = .lazy;
            } else if (p.peek() == '+' and !(q.braces and p.dialect == .oniguruma) and p.dialect != .rust) {
                p.pos += 1;
                greed = .possessive;
            }
            if (p.flags.swap_greed) greed = switch (greed) {
                .greedy => .lazy,
                .lazy => .greedy,
                .possessive => .possessive,
            };
            count += 1;
            const total = p.depth +| height +| count;
            if (total > p.limits.max_depth)
                return p.fail(error.LimitExceeded, qpos, "pattern nesting too deep");
            p.deepest = @max(p.deepest, total);
            cur = try p.node(.{ .repeat = .{ .sub = cur, .min = q.min, .max = q.max, .greed = greed } });
        }
        return cur;
    }

    /// Returns null for constructs that produce no node (comments, flag changes).
    fn parseAtom(p: *Parser, at_start: bool) Error!?*const Node {
        const c = p.src[p.pos];
        if (p.dialect == .posix_bre) switch (c) {
            // A star with nothing to repeat is an ordinary character.
            '*' => {
                p.pos += 1;
                return try p.literal('*');
            },
            // An anchor only at the start of an expression or group, and `$`
            // only at the end of one; elsewhere they are ordinary.
            '^' => {
                p.pos += 1;
                return if (at_start) try p.node(.{ .assertion = .text_start }) else try p.literal('^');
            },
            '$' => {
                p.pos += 1;
                if (p.pos == p.src.len or p.startsWith("\\)") or p.startsWith("\\|"))
                    return try p.node(.{ .assertion = .text_end });
                return try p.literal('$');
            },
            '(', ')', '|', '+', '?', '{', '}' => {
                p.pos += 1;
                return try p.literal(c);
            },
            else => {},
        };
        switch (c) {
            '(' => return p.parseGroup(),
            '[' => {
                // PCRE's start and end of a word, written as if classes.
                if (p.dialect == .perl) {
                    for ([_][]const u8{ "[[:<:]]", "[[:>:]]" }, [_]ast.Assertion{ .word_start, .word_end }) |text, edge| {
                        if (!p.startsWith(text)) continue;
                        p.pos += text.len;
                        return try p.node(.{ .assertion = edge });
                    }
                }
                p.pos += 1;
                var cls = try p.parseClass();
                return try p.classNode(&cls);
            },
            '.' => {
                p.pos += 1;
                return try p.node(.{ .any = p.flags.dot_all });
            },
            '^' => {
                p.pos += 1;
                return try p.node(.{ .assertion = if (p.flags.line_anchors) .line_start else .text_start });
            },
            '$' => {
                p.pos += 1;
                // POSIX `$` is the end of the text; Perl's also matches before a final newline.
                return try p.node(.{ .assertion = if (p.flags.line_anchors) .line_end else if (p.posix() or p.dialect == .rust) .text_end else .text_end_or_final_newline });
            },
            '\\' => return p.parseEscape(),
            '*', '+', '?' => return p.fail(error.InvalidPattern, p.pos, "quantifier has nothing to repeat"),
            '{' => {
                // A valid quantifier here has nothing to repeat; otherwise literal.
                const save = p.pos;
                if (try p.tryQuantifier()) |_|
                    return p.fail(error.InvalidPattern, save, "quantifier has nothing to repeat");
                p.pos += 1;
                return try p.literal('{');
            },
            else => {
                const r = try p.literalChar(p.pos);
                p.pos += r.len;
                return r.node;
            },
        }
    }

    pub fn literal(p: *Parser, c: u8) Error!*const Node {
        if (p.flags.ignore_case and std.ascii.isAlphabetic(c)) {
            var s: ByteSet = .{};
            s.add(c);
            s.addAsciiCaseCounterparts();
            return p.node(.{ .set = s });
        }
        return p.node(.{ .byte = c });
    }

    fn parseGroup(p: *Parser) Error!?*const Node {
        const open = p.pos;
        p.pos += 1; // '('
        // Flags set inside a group end with it; `(?i)` alone is the exception
        // and keeps its effect until the enclosing group closes.
        const saved = p.flags;

        if (p.dialect == .posix_ere or !p.eat('?')) {
            p.group_count += 1;
            return p.finishGroup(open, .{ .capture = p.group_count }, saved);
        }
        const c = p.peek() orelse return p.fail(error.InvalidPattern, open, "unterminated group");
        if (p.dialect == .rust) switch (c) {
            '>', '=', '!', '#', '\'' => return p.failKind(.group_construct, open, "group construct not supported by the Rust dialect (look-around, atomic group, comment)"),
            '<' => if (p.startsWith("<=") or p.startsWith("<!"))
                return p.failKind(.look_behind, open, "look-behind is not supported by the Rust dialect"),
            else => {},
        };
        switch (c) {
            ':' => {
                p.pos += 1;
                return p.finishGroup(open, .plain, saved);
            },
            '>' => {
                p.pos += 1;
                return p.finishGroup(open, .atomic, saved);
            },
            '=' => {
                p.pos += 1;
                return p.finishGroup(open, .{ .look = .{ .ahead = true, .negate = false } }, saved);
            },
            '!' => {
                p.pos += 1;
                return p.finishGroup(open, .{ .look = .{ .ahead = true, .negate = true } }, saved);
            },
            '#' => {
                while (p.peek()) |d| : (p.pos += 1) if (d == ')') break;
                if (!p.eat(')')) return p.fail(error.InvalidPattern, open, "unterminated comment");
                return null;
            },
            '<' => {
                if (p.startsWith("<=")) {
                    p.pos += 2;
                    return p.finishGroup(open, .{ .look = .{ .ahead = false, .negate = false } }, saved);
                }
                if (p.startsWith("<!")) {
                    p.pos += 2;
                    return p.finishGroup(open, .{ .look = .{ .ahead = false, .negate = true } }, saved);
                }
                p.pos += 1;
                return p.namedGroup(open, '>', saved);
            },
            '\'' => {
                p.pos += 1;
                return p.namedGroup(open, '\'', saved);
            },
            'P' => {
                p.pos += 1;
                if (!p.eat('<')) return p.fail(error.Unsupported, open, "(?P construct other than (?P<name>");
                return p.namedGroup(open, '>', saved);
            },
            '~' => return p.fail(error.Unsupported, open, "absent operator (?~...)"),
            '|' => return p.fail(error.Unsupported, open, "branch reset group (?|...)"),
            else => return p.parseFlagGroup(open, saved),
        }
    }

    fn namedGroup(p: *Parser, open: usize, close: u8, saved: Flags) Error!?*const Node {
        const start = p.pos;
        while (p.peek()) |d| : (p.pos += 1) {
            if (d == close) break;
            if (!(std.ascii.isAlphanumeric(d) or d == '_'))
                return p.fail(error.InvalidPattern, p.pos, "invalid character in group name");
        }
        if (p.pos == start or !p.eat(close))
            return p.fail(error.InvalidPattern, open, "malformed group name");
        const name = p.src[start .. p.pos - 1];
        // `${1}` in a replacement is a group number, so no name may look like one.
        if (std.ascii.isDigit(name[0]))
            return p.fail(error.InvalidPattern, start, "a group name cannot start with a digit");
        // Perl and Oniguruma allow a name twice; references use the first.
        if (p.dialect == .rust) for (p.names.items) |n| if (std.mem.eql(u8, n.name, name))
            return p.fail(error.InvalidPattern, start, "duplicate group name");
        p.group_count += 1;
        try p.names.append(p.arena, .{ .name = name, .index = p.group_count });
        return p.finishGroup(open, .{ .capture = p.group_count }, saved);
    }

    /// (?flags) or (?flags:subpattern). Flags: i m s x, `-` turns the rest off.
    fn parseFlagGroup(p: *Parser, open: usize, saved: Flags) Error!?*const Node {
        var on = true;
        var f = p.flags;
        while (true) {
            const c = p.peek() orelse return p.fail(error.InvalidPattern, open, "unterminated group");
            p.pos += 1;
            switch (c) {
                '-' => on = false,
                'i' => f.ignore_case = on,
                'x' => f.extended = on,
                'U' => if (p.dialect == .rust) {
                    f.swap_greed = on;
                } else return p.fail(error.Unsupported, p.pos - 1, "unsupported inline flag"),
                'u' => if (p.dialect != .rust) {
                    return p.fail(error.Unsupported, p.pos - 1, "unsupported inline flag");
                } else if (!on) {
                    return p.fail(error.Unsupported, p.pos - 1, "(?-u): Unicode mode is chosen with Options.utf8, not per group");
                },
                // m and s swap meaning between the dialects.
                'm' => switch (p.dialect) {
                    .perl, .posix_ere, .posix_bre, .rust, .pcre => f.line_anchors = on,
                    .oniguruma => f.dot_all = on,
                },
                's' => switch (p.dialect) {
                    .perl, .posix_ere, .posix_bre, .rust, .pcre => f.dot_all = on,
                    .oniguruma => return p.fail(error.InvalidPattern, p.pos - 1, "unknown flag 's' in Oniguruma syntax"),
                },
                ')' => {
                    p.flags = f;
                    return null;
                },
                ':' => {
                    p.flags = f;
                    return p.finishGroup(open, .plain, saved);
                },
                else => return p.fail(error.Unsupported, p.pos - 1, "unsupported inline flag"),
            }
        }
    }

    const GroupKind = union(enum) {
        plain,
        capture: u32,
        atomic,
        look: struct { ahead: bool, negate: bool },
    };

    fn finishGroup(p: *Parser, open: usize, kind: GroupKind, saved: Flags) Error!*const Node {
        p.open_groups += 1;
        const sub = try p.parseAlt();
        p.flags = saved;
        if (!p.eatGroupClose()) return p.fail(error.InvalidPattern, open, "unterminated group");
        p.open_groups -= 1;
        return switch (kind) {
            .plain => p.node(.{ .group = .{ .sub = sub, .index = null } }),
            .capture => |i| p.node(.{ .group = .{ .sub = sub, .index = i } }),
            .atomic => p.node(.{ .atomic = sub }),
            .look => |l| p.node(.{ .look = .{ .sub = sub, .ahead = l.ahead, .negate = l.negate } }),
        };
    }

    // ---- escapes -------------------------------------------------------

    /// The class for \d \w \s \h and their negations, or null for any other letter.
    fn classEscape(p: *Parser, c: u8) Error!?Class {
        var s: ByteSet = .{};
        if (p.unicode_mode and unicode.enabled) {
            // Unicode-aware (UTS #18, Annex C).
            const table: ?unicode.Table = switch (std.ascii.toLower(c)) {
                'd' => unicode.digit,
                'w' => unicode.word,
                's' => unicode.space,
                else => null,
            };
            if (table) |tbl| {
                var cls: Class = .{};
                try p.classAddTable(&cls, tbl, std.ascii.isUpper(c));
                return cls;
            }
        }
        switch (std.ascii.toLower(c)) {
            'd' => s.addRange('0', '9'),
            'w' => {
                s.addRange('a', 'z');
                s.addRange('A', 'Z');
                s.addRange('0', '9');
                s.add('_');
            },
            's' => {
                s.add(' ');
                s.addRange('\t', '\r');
            },
            'h' => switch (p.dialect) {
                .oniguruma => {
                    s.addRange('0', '9');
                    s.addRange('a', 'f');
                    s.addRange('A', 'F');
                },
                .rust => return null, // no \h in the Rust syntax
                .perl, .posix_ere, .posix_bre, .pcre => {
                    s.add(' ');
                    s.add('\t');
                },
            },
            else => return null,
        }
        return try p.classFromSet(s, std.ascii.isUpper(c));
    }

    /// A single-character escape (after the backslash): \n \t \xHH \x{H..} \0oo and
    /// escaped punctuation. A byte in byte mode, a scalar value in utf8 mode. The cursor is just past the escape letter.
    fn scalarFromHex(p: *Parser, digits: []const u8, at: usize) Error!u21 {
        // parseInt would also take a sign, and `_` between digits, which Perl
        // allows but the Rust syntax does not.
        for (digits) |d| if (!std.ascii.isHex(d) and !(d == '_' and p.dialect != .rust))
            return p.fail(error.InvalidPattern, at, "invalid hexadecimal escape");
        const v = std.fmt.parseInt(u32, digits, 16) catch
            return p.fail(error.InvalidPattern, at, "invalid hexadecimal escape");
        if (p.utf8) {
            if (v > ucp.max_scalar) return p.fail(error.InvalidPattern, at, "code point above U+10FFFF");
            if (v >= 0xD800 and v <= 0xDFFF) return p.fail(error.InvalidPattern, at, "surrogate code point");
        } else if (v > 0xff) {
            return p.fail(error.Unsupported, at, "code point above 0xFF (enable utf8 for Unicode matching)");
        }
        return @intCast(v);
    }

    fn byteEscape(p: *Parser, c: u8, at: usize) Error!?u21 {
        switch (c) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'f' => return 0x0c,
            'v' => return 0x0b,
            'a' => return 0x07,
            'e' => return 0x1b,
            '0' => {
                var v: u32 = 0;
                var n: u8 = 0;
                while (n < 2) : (n += 1) {
                    const d = p.peek() orelse break;
                    if (d < '0' or d > '7') break;
                    v = v * 8 + (d - '0');
                    p.pos += 1;
                }
                return @intCast(v);
            },
            'x' => {
                var digits: []const u8 = undefined;
                if (p.eat('{')) {
                    const s = p.pos;
                    while (p.peek()) |d| : (p.pos += 1) if (d == '}') break;
                    digits = p.src[s..p.pos];
                    if (!p.eat('}')) return p.fail(error.InvalidPattern, at, "unterminated \\x{...}");
                } else {
                    const s = p.pos;
                    while (p.pos - s < 2 and p.pos < p.src.len and std.ascii.isHex(p.src[p.pos])) p.pos += 1;
                    digits = p.src[s..p.pos];
                }
                return try p.scalarFromHex(digits, at);
            },
            // \u7F7F, \u{7F7F} and \U0000007F: Rust only.
            'u', 'U' => {
                if (p.dialect != .rust) return null;
                var digits: []const u8 = undefined;
                if (p.eat('{')) {
                    const s = p.pos;
                    while (p.peek()) |d| : (p.pos += 1) if (d == '}') break;
                    digits = p.src[s..p.pos];
                    if (!p.eat('}')) return p.fail(error.InvalidPattern, at, "unterminated \\u{...}");
                } else {
                    const want: usize = if (c == 'u') 4 else 8;
                    const s = p.pos;
                    while (p.pos - s < want and p.pos < p.src.len and std.ascii.isHex(p.src[p.pos])) p.pos += 1;
                    if (p.pos - s != want) return p.fail(error.InvalidPattern, at, "\\u needs exactly 4 hex digits, \\U exactly 8");
                    digits = p.src[s..p.pos];
                }
                return try p.scalarFromHex(digits, at);
            },
            else => {
                if (std.ascii.isAlphanumeric(c)) return null;
                return c;
            },
        }
    }

    fn parseEscape(p: *Parser) Error!?*const Node {
        const at = p.pos;
        p.pos += 1; // backslash
        const c = p.peek() orelse return p.fail(error.InvalidPattern, at, "pattern ends with a backslash");
        p.pos += 1;

        if (p.dialect == .rust) switch (c) {
            '1'...'9', 'k' => return p.failKind(.back_reference, at, "back-references are not supported by the Rust dialect"),
            'Z', 'G', 'R', 'X', 'K', 'C', 'Q', 'E' => return p.fail(error.InvalidPattern, at, "unrecognized escape sequence in the Rust dialect"),
            else => {},
        };
        // An escaped non-ASCII character stands for itself in every dialect.
        if (p.utf8 and c >= 0x80) {
            p.pos -= 1;
            const d = p.decodeAt(p.pos);
            p.pos += d.len;
            return try p.literalCp(d.cp);
        }
        if (p.posix()) return p.posixEscape(c, at);
        if (try p.classEscape(c)) |found| {
            var cls = found;
            return try p.classNode(&cls);
        }
        switch (c) {
            'b' => {
                if (p.dialect == .rust) if (try p.specialWordBoundary(at)) |a|
                    return try p.node(.{ .assertion = a });
                return try p.node(.{ .assertion = .word_boundary });
            },
            'B' => return try p.node(.{ .assertion = .not_word_boundary }),
            // Word start and end in Rust; elsewhere the characters themselves.
            '<' => if (p.dialect == .rust) return try p.node(.{ .assertion = .word_start }),
            '>' => if (p.dialect == .rust) return try p.node(.{ .assertion = .word_end }),
            'A' => return try p.node(.{ .assertion = .text_start }),
            'z' => return try p.node(.{ .assertion = .text_end }),
            'Z' => return try p.node(.{ .assertion = .text_end_or_final_newline }),
            'G' => return try p.node(.{ .assertion = .search_start }),
            'p', 'P' => {
                var cls = try p.propertyClass(c == 'P', at);
                if (p.flags.ignore_case) try p.classFoldCase(&cls);
                return try p.classNode(&cls);
            },
            'R', 'X', 'K', 'C' => return p.fail(error.Unsupported, at, "unsupported escape"),
            'E' => return null,
            'k' => {
                const open = p.peek() orelse return p.fail(error.InvalidPattern, at, "malformed \\k");
                const close: u8 = switch (open) {
                    '<' => '>',
                    '\'' => '\'',
                    else => return p.fail(error.InvalidPattern, at, "malformed \\k"),
                };
                p.pos += 1;
                const s = p.pos;
                while (p.peek()) |d| : (p.pos += 1) if (d == close) break;
                const name = p.src[s..p.pos];
                if (!p.eat(close)) return p.fail(error.InvalidPattern, at, "malformed \\k");
                for (p.names.items) |n| if (std.mem.eql(u8, n.name, name))
                    return try p.node(.{ .backref = .{ .index = n.index, .ignore_case = p.flags.ignore_case } });
                return p.fail(error.InvalidPattern, at, "reference to unknown group name");
            },
            '1'...'9' => {
                p.pos -= 1;
                const n = p.number().?;
                // As in Perl: \10 and up refer to a group only if that many
                // have been opened, and are otherwise an octal escape.
                if (n >= 10 and n > p.group_count and c <= '7') return try p.octalEscape(at);
                if (n > p.max_backref) {
                    p.max_backref = n;
                    p.backref_pos = at;
                }
                return try p.node(.{ .backref = .{ .index = n, .ignore_case = p.flags.ignore_case } });
            },
            else => {},
        }
        if (try p.byteEscape(c, at)) |cp| return try p.literalCp(cp);
        return p.fail(error.InvalidPattern, at, "unknown escape sequence");
    }

    /// Up to three octal digits after the backslash at `at`; any digits after
    /// them are ordinary characters.
    fn octalEscape(p: *Parser, at: usize) Error!*const Node {
        p.pos = at + 1;
        var v: u32 = 0;
        while (p.pos < p.src.len and p.pos - at <= 3) : (p.pos += 1) {
            const d = p.src[p.pos];
            if (d < '0' or d > '7') break;
            v = v * 8 + (d - '0');
        }
        if (!p.utf8 and v > 0xff)
            return p.fail(error.Unsupported, at, "code point above 0xFF (enable utf8 for Unicode matching)");
        return p.literalCp(@intCast(v));
    }

    /// Rust's `\b{start}` and `\b{end}`; the cursor is just past the `b`. Null
    /// when no name follows, so a `{` there is an ordinary repetition.
    fn specialWordBoundary(p: *Parser, at: usize) Error!?ast.Assertion {
        if (p.pos + 1 >= p.src.len or p.src[p.pos] != '{') return null;
        const first = p.src[p.pos + 1];
        if (!std.ascii.isAlphabetic(first) and first != '-') return null;
        const close = std.mem.indexOfScalarPos(u8, p.src, p.pos, '}') orelse
            return p.fail(error.InvalidPattern, at, "unterminated \\b{...}");
        const name = p.src[p.pos + 1 .. close];
        p.pos = close + 1;
        if (std.mem.eql(u8, name, "start")) return .word_start;
        if (std.mem.eql(u8, name, "end")) return .word_end;
        if (std.mem.eql(u8, name, "start-half") or std.mem.eql(u8, name, "end-half"))
            return p.fail(error.Unsupported, at, "\\b{start-half} and \\b{end-half} are not supported");
        return p.fail(error.InvalidPattern, at, "unknown \\b{...} assertion");
    }

    /// An escape in POSIX ERE (GNU flavour): word and space classes, word
    /// boundaries and back-references; anything else is the character itself.
    fn posixEscape(p: *Parser, c: u8, at: usize) Error!*const Node {
        switch (c) {
            'w', 'W', 's', 'S' => {
                var cls = (try p.classEscape(c)).?;
                return try p.classNode(&cls);
            },
            'b' => return try p.node(.{ .assertion = .word_boundary }),
            'B' => return try p.node(.{ .assertion = .not_word_boundary }),
            '<' => return try p.node(.{ .assertion = .word_start }),
            '>' => return try p.node(.{ .assertion = .word_end }),
            '`' => return try p.node(.{ .assertion = .text_start }),
            '\'' => return try p.node(.{ .assertion = .text_end }),
            '(' => if (p.dialect == .posix_bre) {
                p.group_count += 1;
                return p.finishGroup(at, .{ .capture = p.group_count }, p.flags);
            } else return try p.literal(c),
            '{' => if (p.dialect == .posix_bre) {
                return p.fail(error.InvalidPattern, at, "interval has nothing to repeat");
            } else return try p.literal(c),
            '1'...'9' => {
                const n: u32 = c - '0';
                if (n > p.max_backref) {
                    p.max_backref = n;
                    p.backref_pos = at;
                }
                return try p.node(.{ .backref = .{ .index = n, .ignore_case = p.flags.ignore_case } });
            },
            else => return try p.literal(c),
        }
    }

    // ---- character classes ----------------------------------------------

    const SetOp = enum { intersection, difference, symmetric };

    /// A set operator in a Rust-dialect class: `&&`, `--` or `~~`.
    fn setOpAhead(p: *Parser) ?SetOp {
        if (p.dialect != .rust) return null;
        if (p.startsWith("&&")) return .intersection;
        if (p.startsWith("--")) return .difference;
        if (p.startsWith("~~")) return .symmetric;
        return null;
    }

    fn classCopy(p: *Parser, c: Class) Error!Class {
        var out: Class = .{ .bytes = c.bytes };
        try out.ranges.appendSlice(p.scratch, c.ranges.items);
        return out;
    }

    pub fn classIntersect(p: *Parser, a: *Class, b: *Class) Error!Class {
        try ucp.normalize(p.scratch, &a.ranges);
        try ucp.normalize(p.scratch, &b.ranges);
        var out: Class = .{ .bytes = a.bytes };
        out.bytes.intersectWith(b.bytes);
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.ranges.items.len and j < b.ranges.items.len) {
            const x = a.ranges.items[i];
            const y = b.ranges.items[j];
            const lo = @max(x.lo, y.lo);
            const hi = @min(x.hi, y.hi);
            if (lo <= hi) try out.ranges.append(p.scratch, .{ .lo = lo, .hi = hi });
            if (x.hi < y.hi) i += 1 else j += 1;
        }
        return out;
    }

    fn classSetOp(p: *Parser, op: SetOp, a: *Class, b: *Class) Error!Class {
        switch (op) {
            .intersection => return p.classIntersect(a, b),
            .difference => {
                var nb = try p.classCopy(b.*);
                try p.classInvert(&nb);
                return p.classIntersect(a, &nb);
            },
            .symmetric => {
                var na = try p.classCopy(a.*);
                var nb = try p.classCopy(b.*);
                try p.classInvert(&na);
                try p.classInvert(&nb);
                var left = try p.classIntersect(a, &nb);
                var right = try p.classIntersect(b, &na);
                try p.classUnion(&left, right);
                _ = &right;
                return left;
            },
        }
    }

    /// Cursor is just past '['. Consumes through the closing ']'.
    fn parseClass(p: *Parser) Error!Class {
        const open = p.pos - 1;
        try p.enter();
        defer p.leave();
        const negate = p.eat('^');
        var cls = try p.parseClassSeq(open, true);
        // Rust: `[a-z&&[^aeiou]]`; all the operators have the same precedence
        // and associate to the left.
        while (p.setOpAhead()) |op| {
            p.pos += 2;
            var rhs = try p.parseClassSeq(open, false);
            // Case variants belong to the operands: under (?i), `[a-z--k]`
            // removes `k` and `K`, and `[a&&A]` is not empty.
            if (p.flags.ignore_case) {
                try p.classFoldCase(&cls);
                try p.classFoldCase(&rhs);
            }
            cls = try p.classSetOp(op, &cls, &rhs);
        }
        if (!p.eat(']')) return p.fail(error.InvalidPattern, open, "unterminated character class");
        if (p.flags.ignore_case) try p.classFoldCase(&cls);
        if (negate) try p.classInvert(&cls);
        return cls;
    }

    /// The members of a class up to, not including, the closing ']' or (in
    /// the Rust dialect) a set operator. `first` allows a leading ']' to be
    /// an ordinary character.
    fn parseClassSeq(p: *Parser, open: usize, first_may_be_bracket: bool) Error!Class {
        var cls: Class = .{};
        var first = first_may_be_bracket;
        while (true) {
            const c = p.peek() orelse return p.fail(error.InvalidPattern, open, "unterminated character class");
            if (c == ']' and !first) break;
            if (p.setOpAhead() != null) break;
            first = false;
            if (c == '[') {
                if (p.startsWith("[:")) {
                    if (try p.posixClass()) |pc| {
                        try p.classUnion(&cls, pc);
                        continue;
                    }
                    if (p.posix()) return p.fail(error.InvalidPattern, p.pos, "unterminated [: in a bracket expression");
                }
                try p.rejectCollating();
                // A nested class. POSIX has none: there '[' is a member.
                if (!p.posix()) {
                    p.pos += 1;
                    try p.classUnion(&cls, try p.parseClass());
                    continue;
                }
            }
            if (c == '&' and !p.posix() and p.startsWith("&&"))
                return p.fail(error.Unsupported, p.pos, "class intersection &&");

            const lo = (try p.classItem(&cls)) orelse {
                if (p.dialect == .rust and p.rangeAhead())
                    return p.fail(error.InvalidPattern, p.pos, "a class cannot start a range");
                continue;
            };
            // Range? The '-' is one byte, so test the byte after it.
            if (p.rangeAhead()) {
                const save = p.pos;
                p.pos += 1;
                const nxt = p.peek().?;
                if (nxt == '[' and p.posix()) {
                    // The range ends at '[', unless a [. or [= element starts.
                    try p.rejectCollating();
                    if (p.startsWith("[:")) return p.fail(error.InvalidPattern, save, "a character class cannot end a range");
                } else if (nxt == '[') {
                    p.pos = save; // '-' followed by a nested class: literal '-'
                    try p.classAddCp(&cls, lo);
                    continue;
                }
                var scratch: Class = .{};
                const hi = (try p.classItem(&scratch)) orelse {
                    if (p.dialect == .rust) return p.fail(error.InvalidPattern, save, "a class cannot end a range");
                    // Range to a class escape like [a-\d]: treat '-' literally.
                    try p.classAddCp(&cls, lo);
                    try p.classAddCp(&cls, '-');
                    try p.classUnion(&cls, scratch);
                    continue;
                };
                if (hi < lo) return p.fail(error.InvalidPattern, save, "character class range is reversed");
                try p.classAddRange(&cls, lo, hi);
            } else try p.classAddCp(&cls, lo);
        }
        return cls;
    }

    /// A '-' that makes a range with what follows: not last in the class and
    /// not the Rust `--` operator.
    fn rangeAhead(p: *Parser) bool {
        return p.peek() == '-' and p.pos + 1 < p.src.len and p.src[p.pos + 1] != ']' and
            !(p.dialect == .rust and p.startsWith("--"));
    }

    /// At a '[' inside a class: reports a collating symbol `[.x.]` or an
    /// equivalence class `[=x=]`, which are not supported, instead of reading
    /// it as something else. The Rust and Oniguruma syntaxes nest classes, so
    /// there these are ordinary nested classes.
    fn rejectCollating(p: *Parser) Error!void {
        if (p.dialect == .rust or p.dialect == .oniguruma) return;
        for ([_][2][]const u8{ .{ "[.", ".]" }, .{ "[=", "=]" } }) |pair| {
            if (!p.startsWith(pair[0])) continue;
            if (std.mem.indexOfPos(u8, p.src, p.pos + 2, pair[1]) != null)
                return p.fail(error.Unsupported, p.pos, "collating symbols [. .] and equivalence classes [= =] are not supported");
            if (p.posix()) return p.fail(error.InvalidPattern, p.pos, "unterminated [. or [= in a bracket expression");
        }
    }

    /// One element inside a class. Returns the scalar (or byte) for a single
    /// character, or null after adding a multi-character item (\d, \w, ...)
    /// straight into `cls`.
    fn classItem(p: *Parser, cls: *Class) Error!?u21 {
        const c = p.src[p.pos];
        if (p.utf8 and c >= 0x80) {
            const d = p.decodeAt(p.pos);
            p.pos += d.len;
            return d.cp;
        }
        p.pos += 1;
        // In a POSIX bracket expression a backslash is an ordinary character.
        if (c != '\\' or p.posix()) return c;
        const at = p.pos - 1;
        const e = p.peek() orelse return p.fail(error.InvalidPattern, at, "pattern ends with a backslash");
        if (p.utf8 and e >= 0x80) {
            const d = p.decodeAt(p.pos);
            p.pos += d.len;
            return d.cp;
        }
        p.pos += 1;
        if (try p.classEscape(e)) |found| {
            try p.classUnion(cls, found);
            return null;
        }
        if (p.dialect == .rust and (e == 'b' or e == '<' or e == '>'))
            return p.fail(error.InvalidPattern, at, "an assertion cannot be in a class");
        if (e == 'b') return 0x08; // \b inside a class is backspace
        if (e == 'p' or e == 'P') {
            try p.classUnion(cls, try p.propertyClass(e == 'P', at));
            return null;
        }
        if (try p.byteEscape(e, at)) |cp| return cp;
        return p.fail(error.InvalidPattern, at, "unknown escape sequence in class");
    }

    /// In utf8 mode the classes with a clear Unicode meaning (UTS #18,
    /// Annex C) use the tables; the rest (punct, cntrl, print, graph, xdigit,
    /// ascii) stay ASCII. Null means "not one of those".
    fn posixUnicodeClass(p: *Parser, name: []const u8, neg: bool) Error!?Class {
        var cls: Class = .{};
        if (std.mem.eql(u8, name, "alpha")) {
            try p.classAddTable(&cls, unicode.alphabetic, false);
        } else if (std.mem.eql(u8, name, "alnum")) {
            try p.classAddTable(&cls, unicode.alphabetic, false);
            try p.classAddTable(&cls, unicode.digit, false);
        } else if (std.mem.eql(u8, name, "upper")) {
            try p.classAddTable(&cls, unicode.uppercase, false);
        } else if (std.mem.eql(u8, name, "lower")) {
            try p.classAddTable(&cls, unicode.lowercase, false);
        } else if (std.mem.eql(u8, name, "digit")) {
            try p.classAddTable(&cls, unicode.digit, false);
        } else if (std.mem.eql(u8, name, "space")) {
            try p.classAddTable(&cls, unicode.space, false);
        } else if (std.mem.eql(u8, name, "word")) {
            try p.classAddTable(&cls, unicode.word, false);
        } else if (std.mem.eql(u8, name, "blank")) {
            try p.classAddTable(&cls, unicode.space_separator, false);
            try p.classAddCp(&cls, '\t');
        } else return null;
        if (neg) try p.classInvert(&cls);
        return cls;
    }

    /// At "[:". Returns the set for [:name:] / [:^name:], or null (cursor
    /// unmoved) when this is not a POSIX class, so the caller treats '[' as a
    /// nested class.
    fn posixClass(p: *Parser) Error!?Class {
        const start = p.pos;
        const end = std.mem.indexOfPos(u8, p.src, start + 2, ":]") orelse return null;
        var name = p.src[start + 2 .. end];
        const neg = name.len > 0 and name[0] == '^';
        if (neg) name = name[1..];
        // Only letters can be a class name; anything else is not this syntax.
        for (name) |ch| if (!std.ascii.isAlphabetic(ch)) return null;
        if (p.unicode_mode and unicode.enabled) if (try p.posixUnicodeClass(name, neg)) |cls| {
            p.pos = end + 2;
            return cls;
        };
        var s: ByteSet = .{};
        if (std.mem.eql(u8, name, "alpha")) {
            s.addRange('a', 'z');
            s.addRange('A', 'Z');
        } else if (std.mem.eql(u8, name, "digit")) {
            s.addRange('0', '9');
        } else if (std.mem.eql(u8, name, "alnum")) {
            s.addRange('a', 'z');
            s.addRange('A', 'Z');
            s.addRange('0', '9');
        } else if (std.mem.eql(u8, name, "upper")) {
            s.addRange('A', 'Z');
        } else if (std.mem.eql(u8, name, "lower")) {
            s.addRange('a', 'z');
        } else if (std.mem.eql(u8, name, "space")) {
            s.add(' ');
            s.addRange('\t', '\r');
        } else if (std.mem.eql(u8, name, "blank")) {
            s.add(' ');
            s.add('\t');
        } else if (std.mem.eql(u8, name, "punct")) {
            s.addRange('!', '/');
            s.addRange(':', '@');
            s.addRange('[', '`');
            s.addRange('{', '~');
        } else if (std.mem.eql(u8, name, "xdigit")) {
            s.addRange('0', '9');
            s.addRange('a', 'f');
            s.addRange('A', 'F');
        } else if (std.mem.eql(u8, name, "word")) {
            s.addRange('a', 'z');
            s.addRange('A', 'Z');
            s.addRange('0', '9');
            s.add('_');
        } else if (std.mem.eql(u8, name, "cntrl")) {
            s.addRange(0, 31);
            s.add(127);
        } else if (std.mem.eql(u8, name, "print")) {
            s.addRange(32, 126);
        } else if (std.mem.eql(u8, name, "graph")) {
            s.addRange(33, 126);
        } else if (std.mem.eql(u8, name, "ascii")) {
            s.addRange(0, 127);
        } else return p.fail(error.InvalidPattern, start, "unknown POSIX class name");
        p.pos = end + 2;
        return try p.classFromSet(s, neg);
    }
};

/// Offset of the first byte that is not part of well-formed UTF-8.
fn invalidUtf8At(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return i;
        if (i + n > s.len) return i;
        _ = std.unicode.utf8Decode(s[i..][0..n]) catch return i;
        i += n;
    }
    return null;
}

pub fn parse(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    pattern: []const u8,
    dialect: Dialect,
    ignore_case: bool,
    utf8: bool,
    unicode_mode: bool,
    limits: Limits,
    pcre_options: PcreOptions,
    start_flags: StartFlags,
    diag: *Diagnostic,
) Error!Parsed {
    diag.* = .{};
    if (utf8) if (invalidUtf8At(pattern)) |at| {
        diag.* = .{ .pos = at, .message = "pattern is not valid UTF-8" };
        return error.InvalidPattern;
    };
    if (pattern.len > limits.max_pattern_len) {
        diag.* = .{ .pos = 0, .message = "pattern too long", .kind = .limit };
        return error.LimitExceeded;
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var p: Parser = .{
        .arena = arena,
        .scratch = scratch.allocator(),
        .scratch_state = &scratch,
        .src = pattern,
        .dialect = dialect,
        .utf8 = utf8,
        .unicode_mode = unicode_mode,
        .limits = limits,
        .flags = .{
            .ignore_case = ignore_case,
            .line_anchors = start_flags.multi_line or dialect == .oniguruma,
            .dot_all = start_flags.dot_all or dialect == .posix_ere or dialect == .posix_bre,
            .extended = start_flags.extended,
        },
        .diag = diag,
    };
    if (dialect == .pcre) {
        var x: pcre.Pcre = .{ .p = &p, .utf = utf8, .use_ucp = utf8 and unicode_mode, .dollar_endonly = pcre_options.dollar_endonly };
        p.flags.ascii_d = pcre_options.ascii_digits;
        return x.parsePattern(pcre_options.whole);
    }
    const root = try p.parseAlt();
    if (p.pos < pattern.len) return p.fail(error.InvalidPattern, p.pos, "unmatched ')'");
    if (p.max_backref > p.group_count)
        return p.fail(error.InvalidPattern, p.backref_pos, "reference to a group that does not exist");
    return .{ .root = root, .group_count = p.group_count, .names = p.names.items };
}

/// A copy of `n` with every capture group made a plain group, or an error for
/// a back-reference (which would point at a group that no longer exists).
fn stripCaptures(arena: std.mem.Allocator, n: *const Node) Error!*const Node {
    const out = try arena.create(Node);
    out.* = switch (n.*) {
        .empty, .byte, .any, .set, .cp_set, .assertion, .any_byte => n.*,
        // What refers to a group, and what acts on the search as a whole.
        .backref, .call, .cond, .verb, .match_reset, .script_run, .scan => return error.Unsupported,
        .concat => |items| .{ .concat = try stripAll(arena, items) },
        .alt => |items| .{ .alt = try stripAll(arena, items) },
        .repeat => |r| .{ .repeat = .{ .sub = try stripCaptures(arena, r.sub), .min = r.min, .max = r.max, .greed = r.greed } },
        .group => |g| .{ .group = .{ .sub = try stripCaptures(arena, g.sub), .index = null } },
        .atomic => |sub| .{ .atomic = try stripCaptures(arena, sub) },
        .look => |l| .{ .look = .{ .sub = try stripCaptures(arena, l.sub), .ahead = l.ahead, .negate = l.negate, .atomic = l.atomic } },
    };
    return out;
}

fn stripAll(arena: std.mem.Allocator, items: []const *const Node) Error![]const *const Node {
    const out = try arena.alloc(*const Node, items.len);
    for (items, out) |it, *o| o.* = try stripCaptures(arena, it);
    return out;
}

/// Parses several patterns into one alternation, in order, for a set. Capture
/// groups are dropped (a set reports spans, not groups) and back-references
/// are rejected. On failure `diag.pattern` says which pattern.
pub fn parseSet(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    patterns: []const []const u8,
    dialect: Dialect,
    ignore_case: bool,
    utf8: bool,
    unicode_mode: bool,
    limits: Limits,
    start_flags: StartFlags,
    diag: *Diagnostic,
) Error!Parsed {
    var alts: std.ArrayList(*const Node) = .empty;
    if (dialect == .pcre) {
        diag.* = .{ .message = "a set cannot hold .pcre patterns", .kind = .unsupported, .pattern = patterns.len };
        return error.Unsupported;
    }
    for (patterns, 0..) |pat, i| {
        const one = parse(arena, gpa, pat, dialect, ignore_case, utf8, unicode_mode, limits, .{}, start_flags, diag) catch |e| {
            diag.pattern = i;
            return e;
        };
        const stripped = stripCaptures(arena, one.root) catch |e| {
            if (e == error.Unsupported)
                diag.* = .{ .pos = 0, .message = "back-references are not supported in a set", .kind = .back_reference, .pattern = i };
            return e;
        };
        try alts.append(arena, stripped);
    }
    const root = try arena.create(Node);
    root.* = switch (alts.items.len) {
        0 => .{ .set = .{} }, // an empty set never matches
        1 => alts.items[0].*,
        else => .{ .alt = alts.items },
    };
    return .{ .root = root, .group_count = 0, .names = &.{} };
}
