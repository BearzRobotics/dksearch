// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The CSS that SVG files carry: `<style>` sheets and `style` attributes. Syntax follows CSS Syntax 3 closely
//! enough for real documents; selectors are those of CSS 2.1 and the structural ones of Selectors 3.
//!
//! Following CSS, what cannot be understood is left out: a declaration without a colon, a rule whose selector is
//! unknown, an at-rule other than `@media` for screens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Element = @import("dom.zig").Element;

pub const Declaration = struct { name: []const u8, value: []const u8, important: bool = false };

const spaces = " \t\r\n\x0c";

/// Splits `text` at `end` where it is not inside a string, a bracket or a comment. Comments are left in place.
const Splitter = struct {
    text: []const u8,
    at: usize = 0,
    end: u8,

    fn next(self: *Splitter) ?[]const u8 {
        if (self.at >= self.text.len) return null;
        const start = self.at;
        var depth: usize = 0;
        while (self.at < self.text.len) {
            const c = self.text[self.at];
            if (c == '"' or c == '\'') {
                self.at = skipString(self.text, self.at);
                continue;
            }
            if (c == '/' and self.at + 1 < self.text.len and self.text[self.at + 1] == '*') {
                self.at = skipComment(self.text, self.at);
                continue;
            }
            self.at += 1;
            // Before the bracket is counted: the `}` that closes a nested block is not the one that ends this one.
            if (c == self.end and depth == 0) return self.text[start .. self.at - 1];
            if (c == '(' or c == '[' or c == '{') depth += 1;
            if ((c == ')' or c == ']' or c == '}') and depth > 0) depth -= 1;
        }
        return self.text[start..];
    }
};

/// The position after the string that opens at `at`.
fn skipString(text: []const u8, at: usize) usize {
    const quote = text[at];
    var i = at + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
        } else if (text[i] == quote) return i + 1;
    }
    return text.len;
}

fn skipComment(text: []const u8, at: usize) usize {
    return if (std.mem.indexOfPos(u8, text, at + 2, "*/")) |end| end + 2 else text.len;
}

/// `text` without comments, in the arena.
fn stripComments(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, text, "/*") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '"' or text[i] == '\'') {
            const end = skipString(text, i);
            try out.appendSlice(arena, text[i..end]);
            i = end;
        } else if (text[i] == '/' and i + 1 < text.len and text[i + 1] == '*') {
            i = skipComment(text, i);
            try out.append(arena, ' ');
        } else {
            try out.append(arena, text[i]);
            i += 1;
        }
    }
    return out.items;
}

/// The declarations of a `style` attribute or of a rule's body. Names are lower-cased; values are trimmed. The
/// result borrows from `text` or the arena.
pub fn declarations(arena: Allocator, text: []const u8) Allocator.Error![]const Declaration {
    var out: std.ArrayList(Declaration) = .empty;
    var it: Splitter = .{ .text = try stripComments(arena, text), .end = ';' };
    while (it.next()) |piece| {
        const colon = std.mem.indexOfScalar(u8, piece, ':') orelse continue;
        const name = std.mem.trim(u8, piece[0..colon], spaces);
        var value = std.mem.trim(u8, piece[colon + 1 ..], spaces);
        var important = false;
        if (std.mem.lastIndexOfScalar(u8, value, '!')) |bang| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value[bang + 1 ..], spaces), "important")) {
                important = true;
                value = std.mem.trimEnd(u8, value[0..bang], spaces);
            }
        }
        if (name.len == 0 or value.len == 0) continue;
        // Custom properties keep their case.
        const lower = if (std.mem.startsWith(u8, name, "--")) name else try std.ascii.allocLowerString(arena, name);
        try out.append(arena, .{ .name = lower, .value = value, .important = important });
    }
    return out.items;
}

pub const Simple = union(enum) {
    id: []const u8,
    class: []const u8,
    attribute: struct { name: []const u8, op: Op, value: []const u8 },
    root,
    first_child,
    last_child,
    only_child,
    first_of_type,
    last_of_type,
    /// Matches when the position is `a*n+b` for some n of zero or more.
    nth_child: struct { a: i32, b: i32 },
    not: []const Simple,
    /// A compound that names an element type, inside `:not()`.
    type: []const u8,

    pub const Op = enum { exists, equals, includes, dash, prefix, suffix, contains };
};

pub const Combinator = enum { descendant, child, next_sibling, later_sibling };

pub const Compound = struct {
    /// Empty for any element.
    type: []const u8 = "",
    simples: []const Simple = &.{},
    /// How this compound relates to the one before it.
    combinator: Combinator = .descendant,
};

pub const Selector = struct {
    compounds: []const Compound,
    /// Ids, then classes and attributes, then types, each capped so that they compare as one number.
    specificity: u32,

    pub fn matches(self: Selector, element: *const Element) bool {
        return matchFrom(self.compounds, self.compounds.len - 1, element);
    }

    /// Compounds are matched from the right; each combinator says where the one before it may be.
    fn matchFrom(compounds: []const Compound, i: usize, element: *const Element) bool {
        if (!matchCompound(compounds[i], element)) return false;
        if (i == 0) return true;
        switch (compounds[i].combinator) {
            .child => return if (element.parent) |p| matchFrom(compounds, i - 1, p) else false,
            .descendant => {
                var at = element.parent;
                while (at) |p| : (at = p.parent) if (matchFrom(compounds, i - 1, p)) return true;
                return false;
            },
            .next_sibling => return if (previous(element)) |p| matchFrom(compounds, i - 1, p) else false,
            .later_sibling => {
                var at = previous(element);
                while (at) |p| : (at = previous(p)) if (matchFrom(compounds, i - 1, p)) return true;
                return false;
            },
        }
    }

    fn previous(element: *const Element) ?*Element {
        const parent = element.parent orelse return null;
        var last: ?*Element = null;
        for (parent.children.items) |n| if (n == .element) {
            if (n.element == element) return last;
            last = n.element;
        };
        return null;
    }

    fn matchCompound(c: Compound, e: *const Element) bool {
        if (c.type.len > 0 and !std.mem.eql(u8, c.type, e.local())) return false;
        for (c.simples) |s| if (!matchSimple(s, e)) return false;
        return true;
    }

    const Position = struct { index: usize = 1, count: usize = 0, type_index: usize = 1, type_count: usize = 0 };

    fn position(e: *const Element) Position {
        const parent = e.parent orelse return .{ .count = 1, .type_count = 1 };
        var p: Position = .{};
        var seen = false;
        for (parent.children.items) |n| if (n == .element) {
            const same = std.mem.eql(u8, n.element.name, e.name);
            p.count += 1;
            if (same) p.type_count += 1;
            if (n.element == e) seen = true else if (!seen) {
                p.index += 1;
                if (same) p.type_index += 1;
            }
        };
        return p;
    }

    fn matchSimple(s: Simple, e: *const Element) bool {
        switch (s) {
            .id => |id| return std.mem.eql(u8, e.get("id") orelse e.get("xml:id") orelse return false, id),
            .class => |class| {
                var it = std.mem.tokenizeAny(u8, e.get("class") orelse return false, spaces);
                while (it.next()) |word| if (std.mem.eql(u8, word, class)) return true;
                return false;
            },
            .attribute => |a| {
                const v = e.get(a.name) orelse return false;
                switch (a.op) {
                    .exists => return true,
                    .equals => return std.mem.eql(u8, v, a.value),
                    .includes => {
                        var it = std.mem.tokenizeAny(u8, v, spaces);
                        while (it.next()) |word| if (std.mem.eql(u8, word, a.value)) return true;
                        return false;
                    },
                    .dash => return std.mem.eql(u8, v, a.value) or (v.len > a.value.len and v[a.value.len] == '-' and std.mem.startsWith(u8, v, a.value)),
                    .prefix => return a.value.len > 0 and std.mem.startsWith(u8, v, a.value),
                    .suffix => return a.value.len > 0 and std.mem.endsWith(u8, v, a.value),
                    .contains => return a.value.len > 0 and std.mem.indexOf(u8, v, a.value) != null,
                }
            },
            .root => return e.parent == null,
            .first_child => return position(e).index == 1,
            .last_child => {
                const p = position(e);
                return p.index == p.count;
            },
            .only_child => return position(e).count == 1,
            .first_of_type => return position(e).type_index == 1,
            .last_of_type => {
                const p = position(e);
                return p.type_index == p.type_count;
            },
            .nth_child => |n| {
                const i: i64 = @intCast(position(e).index);
                const rest = i - n.b;
                if (n.a == 0) return rest == 0;
                return @rem(rest, n.a) == 0 and @divTrunc(rest, n.a) >= 0;
            },
            .not => |list| {
                for (list) |inner| if (!matchSimple(inner, e)) return true;
                return false;
            },
            .type => |t| return std.mem.eql(u8, e.local(), t),
        }
    }
};

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

const SelectorParser = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,
    ids: u32 = 0,
    classes: u32 = 0,
    types: u32 = 0,

    const Error = Allocator.Error || error{Unknown};

    fn peek(self: *const SelectorParser) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn space(self: *SelectorParser) bool {
        const start = self.at;
        while (self.at < self.text.len and std.mem.indexOfScalar(u8, spaces, self.text[self.at]) != null) self.at += 1;
        return self.at > start;
    }

    /// An identifier, with `\x` standing for the character x.
    fn name(self: *SelectorParser) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (self.at < self.text.len) {
            var c = self.text[self.at];
            if (c == '\\' and self.at + 1 < self.text.len) {
                self.at += 1;
                c = self.text[self.at];
            } else if (!isNameChar(c)) break;
            try out.append(self.arena, c);
            self.at += 1;
        }
        if (out.items.len == 0) return error.Unknown;
        return out.items;
    }

    /// Type, `*`, or nothing, then any number of simple selectors.
    fn compound(self: *SelectorParser, combinator: Combinator) Error!Compound {
        var out: Compound = .{ .combinator = combinator };
        var simples: std.ArrayList(Simple) = .empty;
        var any = false;
        if (self.peek() == '*') {
            self.at += 1;
            any = true;
        } else if (isNameChar(self.peek()) or self.peek() == '\\') {
            out.type = try self.name();
            self.types += 1;
            any = true;
        }
        while (self.at < self.text.len) {
            switch (self.peek()) {
                '#' => {
                    self.at += 1;
                    try simples.append(self.arena, .{ .id = try self.name() });
                    self.ids += 1;
                },
                '.' => {
                    self.at += 1;
                    try simples.append(self.arena, .{ .class = try self.name() });
                    self.classes += 1;
                },
                '[' => try simples.append(self.arena, try self.attribute()),
                ':' => try simples.append(self.arena, try self.pseudo()),
                else => break,
            }
        }
        if (!any and simples.items.len == 0) return error.Unknown;
        out.simples = simples.items;
        return out;
    }

    fn attribute(self: *SelectorParser) Error!Simple {
        self.at += 1;
        _ = self.space();
        var attr = try self.name();
        // `[xlink|href]` names a namespaced attribute; the file's own prefix is what there is to compare.
        if (self.peek() == '|' and self.at + 1 < self.text.len and self.text[self.at + 1] != '=') {
            self.at += 1;
            attr = try std.fmt.allocPrint(self.arena, "{s}:{s}", .{ attr, try self.name() });
        }
        _ = self.space();
        var op: Simple.Op = .exists;
        var value: []const u8 = "";
        if (self.peek() != ']') {
            op = switch (self.peek()) {
                '=' => .equals,
                '~' => .includes,
                '|' => .dash,
                '^' => .prefix,
                '$' => .suffix,
                '*' => .contains,
                else => return error.Unknown,
            };
            if (op != .equals) self.at += 1;
            if (self.peek() != '=') return error.Unknown;
            self.at += 1;
            _ = self.space();
            if (self.peek() == '"' or self.peek() == '\'') {
                const end = skipString(self.text, self.at);
                if (end < self.at + 2) return error.Unknown;
                value = self.text[self.at + 1 .. end - 1];
                self.at = end;
            } else value = try self.name();
            _ = self.space();
        }
        if (self.peek() != ']') return error.Unknown;
        self.at += 1;
        self.classes += 1;
        return .{ .attribute = .{ .name = attr, .op = op, .value = value } };
    }

    fn pseudo(self: *SelectorParser) Error!Simple {
        self.at += 1;
        const word = try self.name();
        const eq = std.ascii.eqlIgnoreCase;
        if (self.peek() != '(') {
            self.classes += 1;
            if (eq(word, "root")) return .root;
            if (eq(word, "first-child")) return .first_child;
            if (eq(word, "last-child")) return .last_child;
            if (eq(word, "only-child")) return .only_child;
            if (eq(word, "first-of-type")) return .first_of_type;
            if (eq(word, "last-of-type")) return .last_of_type;
            // States such as `:hover` never hold in a still picture.
            return error.Unknown;
        }
        self.at += 1;
        _ = self.space();
        if (eq(word, "not")) {
            const inner = try self.compound(.descendant);
            var list: std.ArrayList(Simple) = .empty;
            if (inner.type.len > 0) try list.append(self.arena, .{ .type = inner.type });
            try list.appendSlice(self.arena, inner.simples);
            _ = self.space();
            if (self.peek() != ')') return error.Unknown;
            self.at += 1;
            return .{ .not = list.items };
        }
        if (!eq(word, "nth-child")) return error.Unknown;
        const close = std.mem.indexOfScalarPos(u8, self.text, self.at, ')') orelse return error.Unknown;
        var compact: std.ArrayList(u8) = .empty;
        for (self.text[self.at..close]) |c| if (std.mem.indexOfScalar(u8, spaces, c) == null) try compact.append(self.arena, std.ascii.toLower(c));
        self.at = close + 1;
        self.classes += 1;
        const t = compact.items;
        if (std.mem.eql(u8, t, "odd")) return .{ .nth_child = .{ .a = 2, .b = 1 } };
        if (std.mem.eql(u8, t, "even")) return .{ .nth_child = .{ .a = 2, .b = 0 } };
        const n = std.mem.indexOfScalar(u8, t, 'n') orelse return .{ .nth_child = .{ .a = 0, .b = std.fmt.parseInt(i32, t, 10) catch return error.Unknown } };
        const before = t[0..n];
        const a: i32 = if (before.len == 0 or std.mem.eql(u8, before, "+")) 1 else if (std.mem.eql(u8, before, "-")) -1 else std.fmt.parseInt(i32, before, 10) catch return error.Unknown;
        const after = t[n + 1 ..];
        const b: i32 = if (after.len == 0) 0 else std.fmt.parseInt(i32, after, 10) catch return error.Unknown;
        return .{ .nth_child = .{ .a = a, .b = b } };
    }

    fn selector(self: *SelectorParser) Error!Selector {
        var compounds: std.ArrayList(Compound) = .empty;
        _ = self.space();
        try compounds.append(self.arena, try self.compound(.descendant));
        while (true) {
            const gap = self.space();
            if (self.at >= self.text.len) break;
            const combinator: Combinator = switch (self.peek()) {
                '>' => .child,
                '+' => .next_sibling,
                '~' => .later_sibling,
                else => if (gap) .descendant else return error.Unknown,
            };
            if (combinator != .descendant) {
                self.at += 1;
                _ = self.space();
            }
            try compounds.append(self.arena, try self.compound(combinator));
        }
        return .{
            .compounds = compounds.items,
            .specificity = @as(u32, @min(self.ids, 255)) << 16 | @as(u32, @min(self.classes, 255)) << 8 | @min(self.types, 255),
        };
    }
};

/// One selector; null if it is not understood.
pub fn parseSelector(arena: Allocator, text: []const u8) Allocator.Error!?Selector {
    var p: SelectorParser = .{ .arena = arena, .text = std.mem.trim(u8, text, spaces) };
    return p.selector() catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unknown => null,
    };
}

pub const Rule = struct {
    selector: Selector,
    declarations: []const Declaration,
};

/// A style sheet: every rule with one selector each, in the order written. Allocate from an arena.
pub const Sheet = struct {
    rules: std.ArrayList(Rule) = .empty,
    /// The descriptors of each `@font-face`.
    font_faces: std.ArrayList([]const Declaration) = .empty,

    pub fn add(self: *Sheet, arena: Allocator, source: []const u8) Allocator.Error!void {
        const text = try stripComments(arena, source);
        try self.addBlock(arena, text, 0);
    }

    const max_font_faces = 256;

    fn addBlock(self: *Sheet, arena: Allocator, text: []const u8, depth: u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < text.len) {
            // Sheets inside XML comments or CDATA markers are an old habit.
            if (std.mem.indexOfScalar(u8, spaces, text[i]) != null) {
                i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "<!--")) {
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "-->")) {
                i += 3;
                continue;
            }
            // Find the `{` or `;` that ends the prelude.
            const start = i;
            while (i < text.len and text[i] != '{' and !(text[i] == ';' and text[start] == '@')) {
                i = if (text[i] == '"' or text[i] == '\'') skipString(text, i) else i + 1;
            }
            const prelude = std.mem.trim(u8, text[start..i], spaces);
            if (i >= text.len) break;
            if (text[i] == ';') {
                i += 1;
                continue;
            }
            var body: Splitter = .{ .text = text, .at = i + 1, .end = '}' };
            const inner = body.next() orelse break;
            i = body.at;
            if (prelude.len == 0) continue;
            if (prelude[0] == '@') {
                if (std.ascii.eqlIgnoreCase(prelude, "@font-face")) {
                    if (self.font_faces.items.len < max_font_faces) try self.font_faces.append(arena, try declarations(arena, inner));
                } else if (depth < 4 and appliesMedia(prelude)) try self.addBlock(arena, inner, depth + 1);
                continue;
            }
            const decls = try declarations(arena, inner);
            var list: Splitter = .{ .text = prelude, .end = ',' };
            while (list.next()) |one| {
                // CSS drops the whole rule when one selector of the list is not understood.
                if (try parseSelector(arena, one) == null) break;
            } else {
                list.at = 0;
                while (list.next()) |one| try self.rules.append(arena, .{ .selector = (try parseSelector(arena, one)).?, .declarations = decls });
            }
        }
    }

    /// `@media` rules that hold for a screen.
    fn appliesMedia(prelude: []const u8) bool {
        if (!std.ascii.startsWithIgnoreCase(prelude, "@media")) return false;
        var it = std.mem.splitScalar(u8, prelude["@media".len..], ',');
        while (it.next()) |query| {
            const q = std.mem.trim(u8, query, spaces);
            if (q.len == 0 or std.ascii.eqlIgnoreCase(q, "all") or std.ascii.eqlIgnoreCase(q, "screen") or std.ascii.startsWithIgnoreCase(q, "screen ")) return true;
        }
        return false;
    }
};

const testing = std.testing;
const Document = @import("dom.zig").Document;

test "declarations keep what is quoted or bracketed together" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const d = try declarations(ar.allocator(), " FILL : url(data:a;b) ; font-family:'a;b'; /* stroke:x; */ stroke:red !important;bad;:x");
    try testing.expectEqual(@as(usize, 3), d.len);
    try testing.expectEqualStrings("fill", d[0].name);
    try testing.expectEqualStrings("url(data:a;b)", d[0].value);
    try testing.expectEqualStrings("'a;b'", d[1].value);
    try testing.expectEqualStrings("red", d[2].value);
    try testing.expect(d[2].important and !d[0].important);
}

test "selectors find the elements they name" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const doc = try Document.parse(testing.allocator, "<svg xmlns='http://www.w3.org/2000/svg'><g class='layer top' id='l'><rect/><circle data-n='ab-c'/><rect id='last'/></g></svg>", .{}, null);
    defer doc.destroy();
    const last = (try doc.byId(testing.allocator, "last")).?;
    const circle = doc.root.childNamed("g").?.childNamed("circle").?;
    for ([_][]const u8{ "rect", "*", "#last", "g > rect", "svg rect", ".layer rect", "g.top.layer > *", "circle + rect", "rect ~ rect", "rect:last-child", "rect:nth-child(odd)", "rect:nth-child(3)", ":not(circle)", "g#l rect:last-of-type" }) |text|
        try testing.expect((try parseSelector(a, text)).?.matches(last));
    for ([_][]const u8{ "svg > rect", "rect:first-child", ".layer", "g + rect", "rect:not(#last)", "rect:nth-child(2n)" }) |text|
        try testing.expect(!(try parseSelector(a, text)).?.matches(last));
    for ([_][]const u8{ "[data-n]", "[data-n='ab-c']", "[data-n|=ab]", "[data-n^=\"a\"]", "[data-n$=c]", "[data-n*=b-]" }) |text|
        try testing.expect((try parseSelector(a, text)).?.matches(circle));
    for ([_][]const u8{ "", ">", "a >", "a:hover", "a::before", "[x", "a{" }) |bad| try testing.expect(try parseSelector(a, bad) == null);
    try testing.expect((try parseSelector(a, "#a .b c")).?.specificity == 1 << 16 | 1 << 8 | 1);
}

test "a sheet keeps its rules and passes over the rest" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var sheet: Sheet = .{};
    try sheet.add(a,
        \\<!-- @import url(x.css);
        \\/* c { d: e } */
        \\rect, .a { fill: red }
        \\a:hover, b { fill: green }
        \\@media print { c { fill: blue } }
        \\@media screen, print { d { fill: blue } }
        \\@font-face { font-family: x }
        \\e { fill: url("}") } -->
    );
    try testing.expectEqual(@as(usize, 4), sheet.rules.items.len);
    try testing.expectEqualStrings("url(\"}\")", sheet.rules.items[3].declarations[0].value);
    var prng = std.Random.DefaultPrng.init(3);
    const alphabet = "ab.#[]:(){};,\"'/*@ >+~=\\-n2";
    var buf: [80]u8 = undefined;
    for (0..1500) |_| {
        for (&buf) |*c| c.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        var s: Sheet = .{};
        try s.add(a, &buf);
        _ = try declarations(a, &buf);
        _ = try parseSelector(a, buf[0..prng.random().uintLessThan(usize, 20)]);
    }
}
