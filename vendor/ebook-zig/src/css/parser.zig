// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! CSS parser: CSS Syntax Module Level 3 §5,
//! https://www.w3.org/TR/css-syntax-3/. It builds rules, declarations and
//! component values. It does not know properties or selectors, and does no
//! cascade or layout.
//!
//! CSS recovers from any syntax error by dropping the broken part, as the
//! specification says, so the only failures are `Limits` and memory.
//!
//! One departure in method, not in result: where the specification parses a
//! declaration, fails, and reparses the same text as a rule (§5.5.5), this
//! gives up on the declaration as soon as a `{}`-block rules it out. Without
//! that, `a:{} a:{} ...` takes quadratic time.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const diagnostics = @import("../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../limits.zig").Limits;
const tokenizer = @import("tokenizer.zig");
pub const Token = tokenizer.Token;

/// A function (`name(...)`) or a `{}`, `[]` or `()` block.
pub const Group = struct {
    /// `.function`, `.open_curly`, `.open_square` or `.open_paren`.
    open: tokenizer.Type,
    /// The function's name; "" for a block.
    name: []const u8,
    values: []const Value,
};

pub const Value = union(enum) {
    token: Token,
    group: *const Group,

    fn is(v: Value, kind: tokenizer.Type) bool {
        return v == .token and v.token.type == kind;
    }
};

pub const Declaration = struct {
    name: []const u8,
    /// Without `!important` and surrounding white space.
    value: []const Value,
    important: bool,
};

pub const Rule = struct {
    kind: enum {
        /// `@name prelude;` or `@name prelude { ... }`.
        at,
        /// `prelude { ... }`, normally a style rule with a selector prelude.
        qualified,
        /// Declarations that follow a nested rule inside a block.
        nested_declarations,
    },
    /// At-rules only, without the `@`.
    name: []const u8 = "",
    prelude: []const Value = &.{},
    /// False for an at-rule ended by `;`.
    block: bool = false,
    /// The declarations before the first nested rule.
    declarations: []const Declaration = &.{},
    rules: []const Rule = &.{},
};

/// One thing found in a block, in order (§5.5.5).
pub const Item = union(enum) {
    declaration: Declaration,
    rule: Rule,
};

const Parser = struct {
    arena: Allocator,
    /// Preprocessed input.
    input: []const u8,
    tokens: []const Token,
    i: usize = 0,
    depth: u32 = 0,
    max_depth: u32,

    const Fail = error{ OutOfMemory, LimitExceeded };

    fn peek(p: *const Parser) ?Token {
        return if (p.i < p.tokens.len) p.tokens[p.i] else null;
    }

    fn peekIs(p: *const Parser, kind: tokenizer.Type) bool {
        return p.i < p.tokens.len and p.tokens[p.i].type == kind;
    }

    fn skipWhitespace(p: *Parser) void {
        while (p.peekIs(.whitespace)) p.i += 1;
    }

    fn enter(p: *Parser) Fail!void {
        if (p.depth >= p.max_depth) return error.LimitExceeded;
        p.depth += 1;
    }

    /// §5.5.8–5.5.10. The caller has checked there is a token.
    fn componentValue(p: *Parser) Fail!Value {
        const t = p.tokens[p.i];
        p.i += 1;
        const close: tokenizer.Type = switch (t.type) {
            .open_curly => .close_curly,
            .open_square => .close_square,
            .open_paren, .function => .close_paren,
            else => return .{ .token = t },
        };
        try p.enter();
        defer p.depth -= 1;
        var values: std.ArrayList(Value) = .empty;
        while (p.peek()) |next| {
            if (next.type == close) {
                p.i += 1;
                break;
            }
            try values.append(p.arena, try p.componentValue());
        }
        const group = try p.arena.create(Group);
        group.* = .{ .open = t.type, .name = if (t.type == .function) t.value else "", .values = values.items };
        return .{ .group = group };
    }

    /// §5.5.7.
    fn valueList(p: *Parser, stop: ?tokenizer.Type, nested: bool) Fail![]const Value {
        var values: std.ArrayList(Value) = .empty;
        while (p.peek()) |t| {
            if (stop != null and t.type == stop.?) break;
            if (nested and t.type == .close_curly) break;
            try values.append(p.arena, try p.componentValue());
        }
        return values.items;
    }

    /// §5.5.1.
    fn stylesheetContents(p: *Parser) Fail![]const Rule {
        var rules: std.ArrayList(Rule) = .empty;
        while (p.peek()) |t| switch (t.type) {
            .whitespace, .cdo, .cdc => p.i += 1,
            .at_keyword => try rules.append(p.arena, try p.atRule(false)),
            else => switch (try p.qualifiedRule(null, false)) {
                .rule => |r| try rules.append(p.arena, r),
                .nothing, .invalid => {},
            },
        };
        return rules.items;
    }

    /// §5.5.2.
    fn atRule(p: *Parser, nested: bool) Fail!Rule {
        var rule: Rule = .{ .kind = .at, .name = p.tokens[p.i].value };
        p.i += 1;
        var prelude: std.ArrayList(Value) = .empty;
        while (p.peek()) |t| switch (t.type) {
            .semicolon => {
                p.i += 1;
                break;
            },
            .close_curly => {
                if (nested) break;
                try prelude.append(p.arena, .{ .token = t });
                p.i += 1;
            },
            .open_curly => {
                try p.fillBlock(&rule);
                break;
            },
            else => try prelude.append(p.arena, try p.componentValue()),
        };
        rule.prelude = prelude.items;
        return rule;
    }

    const Qualified = union(enum) { rule: Rule, nothing, invalid };

    /// §5.5.3.
    fn qualifiedRule(p: *Parser, stop: ?tokenizer.Type, nested: bool) Fail!Qualified {
        var prelude: std.ArrayList(Value) = .empty;
        while (p.peek()) |t| {
            if (stop != null and t.type == stop.?) return .nothing;
            switch (t.type) {
                .close_curly => {
                    if (nested) return .nothing;
                    try prelude.append(p.arena, .{ .token = t });
                    p.i += 1;
                },
                .open_curly => {
                    if (looksLikeCustomProperty(prelude.items)) {
                        if (nested) try p.badDeclaration(true) else _ = try p.componentValue();
                        return .nothing;
                    }
                    var rule: Rule = .{ .kind = .qualified, .prelude = prelude.items };
                    try p.fillBlock(&rule);
                    return .{ .rule = rule };
                },
                else => try prelude.append(p.arena, try p.componentValue()),
            }
        }
        return .nothing;
    }

    /// §5.5.4: consumes a `{}`-block into `rule`.
    fn fillBlock(p: *Parser, rule: *Rule) Fail!void {
        try p.enter();
        defer p.depth -= 1;
        p.i += 1;
        const items = try p.blockContents();
        if (p.peek() != null) p.i += 1;
        rule.block = true;

        var first: usize = 0;
        while (first < items.len and items[first] == .declaration) first += 1;
        const declarations = try p.arena.alloc(Declaration, first);
        for (declarations, items[0..first]) |*d, item| d.* = item.declaration;
        rule.declarations = declarations;

        var rules: std.ArrayList(Rule) = .empty;
        var i = first;
        while (i < items.len) {
            if (items[i] == .rule) {
                try rules.append(p.arena, items[i].rule);
                i += 1;
                continue;
            }
            var end = i;
            while (end < items.len and items[end] == .declaration) end += 1;
            const run = try p.arena.alloc(Declaration, end - i);
            for (run, items[i..end]) |*d, item| d.* = item.declaration;
            try rules.append(p.arena, .{ .kind = .nested_declarations, .declarations = run });
            i = end;
        }
        rule.rules = rules.items;
    }

    /// §5.5.5. Stops before the closing `}`.
    fn blockContents(p: *Parser) Fail![]const Item {
        var items: std.ArrayList(Item) = .empty;
        while (p.peek()) |t| switch (t.type) {
            .whitespace, .semicolon => p.i += 1,
            .close_curly => break,
            .at_keyword => try items.append(p.arena, .{ .rule = try p.atRule(true) }),
            else => {
                const mark = p.i;
                if (try p.declaration(true, true)) |d| {
                    try items.append(p.arena, .{ .declaration = d });
                } else {
                    p.i = mark;
                    switch (try p.qualifiedRule(.semicolon, true)) {
                        .rule => |r| try items.append(p.arena, .{ .rule = r }),
                        .nothing, .invalid => {},
                    }
                }
            },
        };
        return items.items;
    }

    /// §5.5.6. Null means "not a declaration"; the position is then of no use
    /// to a caller that reparses, and past the bad declaration for others.
    fn declaration(p: *Parser, nested: bool, reparses: bool) Fail!?Declaration {
        if (!p.peekIs(.ident)) {
            if (!reparses) try p.badDeclaration(nested);
            return null;
        }
        const name = p.tokens[p.i].value;
        p.i += 1;
        p.skipWhitespace();
        if (!p.peekIs(.colon)) {
            if (!reparses) try p.badDeclaration(nested);
            return null;
        }
        p.i += 1;
        p.skipWhitespace();

        const custom = mem.startsWith(u8, name, "--");
        const value_start = p.i;
        var values: std.ArrayList(Value) = .empty;
        var curly = false;
        var other = false;
        while (p.peek()) |t| {
            if (t.type == .semicolon or (nested and t.type == .close_curly)) break;
            // Found before the block is built: a caller that reparses would
            // otherwise leave a copy behind at every level of nesting.
            if (reparses and !custom and t.type == .open_curly and (curly or other or !try p.onlyImportantAfter(nested))) return null;
            const v = try p.componentValue();
            try values.append(p.arena, v);
            if (custom or v.is(.whitespace)) continue;
            // A `{}`-block must be the whole value (bar `!important`).
            if (v == .group and v.group.open == .open_curly) {
                if (curly or other) return null;
                curly = true;
            } else if (curly) {
                const bang = v.is(.delim) and mem.eql(u8, v.token.value, "!");
                const important = v.is(.ident) and std.ascii.eqlIgnoreCase(v.token.value, "important");
                if (!bang and !important) return null;
            } else other = true;
        }
        const value_end = p.i;

        var list: []const Value = values.items;
        var important = false;
        if (lastNonWhitespace(list, list.len)) |b| {
            if (list[b].is(.ident) and std.ascii.eqlIgnoreCase(list[b].token.value, "important")) {
                if (lastNonWhitespace(list, b)) |a| {
                    if (list[a].is(.delim) and mem.eql(u8, list[a].token.value, "!")) {
                        list = list[0..a];
                        important = true;
                    }
                }
            }
        }
        while (list.len != 0 and list[list.len - 1].is(.whitespace)) list = list[0 .. list.len - 1];

        if (!custom) {
            var blocks: usize = 0;
            var others: usize = 0;
            for (list) |v| {
                if (v == .group and v.group.open == .open_curly) blocks += 1 else if (!v.is(.whitespace)) others += 1;
            }
            if (blocks != 0 and blocks + others > 1) return null;
            if (value_end > value_start and std.ascii.eqlIgnoreCase(name, "unicode-range"))
                list = try p.unicodeRangeValue(p.input[p.tokens[value_start].start..p.tokens[value_end - 1].end]);
        }
        return .{ .name = name, .value = list, .important = important };
    }

    /// §5.5.11: the value read again, with unicode-range tokens allowed.
    fn unicodeRangeValue(p: *Parser, source: []const u8) Fail![]const Value {
        // Only the part before any `!important` is wanted.
        const text = if (mem.lastIndexOfScalar(u8, source, '!')) |i| source[0..i] else source;
        const tokens = try tokenize(p.arena, mem.trim(u8, text, " \t\n"), true);
        var sub: Parser = .{ .arena = p.arena, .input = p.input, .tokens = tokens, .max_depth = p.max_depth, .depth = p.depth };
        return sub.valueList(null, false);
    }

    /// Whether nothing but `!important` follows the block at the current
    /// position within the declaration. Consumes nothing.
    fn onlyImportantAfter(p: *Parser, nested: bool) Fail!bool {
        const mark = p.i;
        defer p.i = mark;
        try p.skip();
        var seen: enum { nothing, bang, important } = .nothing;
        while (p.peek()) |t| : (p.i += 1) {
            if (t.type == .semicolon or (nested and t.type == .close_curly)) break;
            if (t.type == .whitespace) continue;
            if (seen == .nothing and t.type == .delim and mem.eql(u8, t.value, "!")) {
                seen = .bang;
            } else if (seen == .bang and t.type == .ident and std.ascii.eqlIgnoreCase(t.value, "important")) {
                seen = .important;
            } else return false;
        }
        return seen != .bang;
    }

    /// Passes over one component value without building it.
    fn skip(p: *Parser) Fail!void {
        const t = p.tokens[p.i];
        p.i += 1;
        const close: tokenizer.Type = switch (t.type) {
            .open_curly => .close_curly,
            .open_square => .close_square,
            .open_paren, .function => .close_paren,
            else => return,
        };
        try p.enter();
        defer p.depth -= 1;
        while (p.peek()) |next| {
            if (next.type == close) {
                p.i += 1;
                break;
            }
            try p.skip();
        }
    }

    fn badDeclaration(p: *Parser, nested: bool) Fail!void {
        while (p.peek()) |t| switch (t.type) {
            .semicolon => {
                p.i += 1;
                return;
            },
            .close_curly => {
                if (nested) return;
                p.i += 1;
            },
            else => try p.skip(),
        };
    }
};

fn lastNonWhitespace(values: []const Value, before: usize) ?usize {
    var i = before;
    while (i > 0) {
        i -= 1;
        if (!values[i].is(.whitespace)) return i;
    }
    return null;
}

fn looksLikeCustomProperty(prelude: []const Value) bool {
    var i: usize = 0;
    while (i < prelude.len and prelude[i].is(.whitespace)) i += 1;
    if (i >= prelude.len or !prelude[i].is(.ident) or !mem.startsWith(u8, prelude[i].token.value, "--")) return false;
    i += 1;
    while (i < prelude.len and prelude[i].is(.whitespace)) i += 1;
    return i < prelude.len and prelude[i].is(.colon);
}

fn tokenize(arena: Allocator, input: []const u8, unicode_ranges: bool) Allocator.Error![]const Token {
    var t: tokenizer.Tokenizer = .{ .input = input, .arena = arena, .unicode_ranges = unicode_ranges };
    var tokens: std.ArrayList(Token) = .empty;
    while (try t.next()) |token| try tokens.append(arena, token);
    return tokens.items;
}

/// A parse result and the memory behind it.
pub fn Parsed(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,
        /// Bytes the parse asked for.
        used: usize = 0,

        pub fn deinit(p: *@This()) void {
            p.arena.deinit();
            p.* = undefined;
        }
    };
}

/// What to read the input as (§5.4's entry points).
pub const Entry = enum {
    /// A style sheet file or `<style>` element.
    stylesheet,
    /// The inside of a block, such as a `style` attribute.
    block_contents,
    /// A bare list of component values, such as a media query.
    values,
};

fn Result(comptime entry: Entry) type {
    return switch (entry) {
        .stylesheet => []const Rule,
        .block_contents => []const Item,
        .values => []const Value,
    };
}

/// Parses `bytes`. `resource` names the source in a diagnostic. The result
/// owns all its memory and does not point into `bytes`.
pub fn parse(comptime entry: Entry, gpa: Allocator, bytes: []const u8, resource: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Parsed(Result(entry)) {
    if (bytes.len > limits.max_css_bytes) return limit(diag, resource);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var capped: Capped = .{ .child = arena.allocator(), .left = std.math.cast(usize, limits.max_css_memory) orelse std.math.maxInt(usize) };
    const a = capped.allocator();

    const input = tokenizer.preprocess(a, bytes) catch |err| return if (capped.refused) limit(diag, resource) else err;
    const tokens = tokenize(a, input, false) catch |err| return if (capped.refused) limit(diag, resource) else err;
    var p: Parser = .{ .arena = a, .input = input, .tokens = tokens, .max_depth = limits.max_css_depth };
    const value = (switch (entry) {
        .stylesheet => p.stylesheetContents(),
        // A stray `}` ends a block's contents; skip it and carry on.
        .block_contents => allBlockContents(&p),
        .values => p.valueList(null, false),
    }) catch |err| switch (err) {
        error.OutOfMemory => return if (capped.refused) limit(diag, resource) else error.OutOfMemory,
        error.LimitExceeded => return limit(diag, resource),
    };
    return .{ .arena = arena, .value = value, .used = capped.used };
}

/// Refuses to hand out more than `left` bytes. Used over an arena, so nothing
/// is counted back.
const Capped = struct {
    child: Allocator,
    left: usize,
    used: usize = 0,
    refused: bool = false,

    fn allocator(c: *Capped) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(c: *Capped, n: usize) bool {
        if (n > c.left) {
            c.refused = true;
            return false;
        }
        c.left -= n;
        c.used += n;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        if (!c.take(len)) return null;
        return c.child.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !c.take(new_len - memory.len)) return false;
        return c.child.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !c.take(new_len - memory.len)) return null;
        return c.child.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const c: *Capped = @ptrCast(@alignCast(ctx));
        c.child.rawFree(memory, alignment, ra);
    }
};

fn allBlockContents(p: *Parser) Parser.Fail![]const Item {
    var items: std.ArrayList(Item) = .empty;
    while (true) {
        try items.appendSlice(p.arena, try p.blockContents());
        if (p.peek() == null) return items.items;
        p.i += 1;
    }
}

fn limit(diag: ?*Diagnostic, resource: []const u8) Error {
    Diagnostic.report(diag, .limit_css, resource, null);
    return error.LimitExceeded;
}

const testing = std.testing;

test "style rules, at-rules, nesting and recovery" {
    var sheet = try parse(.stylesheet, testing.allocator,
        \\@charset "utf-8";
        \\@import url(a.css);
        \\h1, h2 > a:hover { color: red; margin: 0 auto !important; broken; &:focus { x: y } z: 1 }
        \\@media screen { p { font: 1em/1.2 "A b" } }
        \\@font-face { font-family: F; unicode-range: U+4E00-9FFF, u+30?? }
        \\} p {
    , "a.css", .{}, null);
    defer sheet.deinit();
    const rules = sheet.value;
    // The stray `}` joins the next prelude (§5.5.3), so it is a sixth rule.
    try testing.expectEqual(@as(usize, 6), rules.len);
    try testing.expectEqualStrings("import", rules[1].name);
    try testing.expect(!rules[1].block);

    const style = rules[2];
    try testing.expectEqual(@as(usize, 2), style.declarations.len);
    try testing.expectEqualStrings("margin", style.declarations[1].name);
    try testing.expect(style.declarations[1].important);
    try testing.expectEqual(@as(usize, 3), style.declarations[1].value.len);
    try testing.expectEqual(@as(usize, 2), style.rules.len);
    try testing.expectEqualStrings("z", style.rules[1].declarations[0].name);

    try testing.expectEqualStrings("font", rules[3].rules[0].declarations[0].name);
    const range = rules[4].declarations[1].value;
    try testing.expectEqual(@as(u32, 0x9fff), range[0].token.range_end);
    try testing.expectEqual(@as(u32, 0x30ff), range[3].token.range_end);
}

test "a style attribute" {
    var block = try parse(.block_contents, testing.allocator, "color:red; } --x: {a} b; width : 5px", "style", .{}, null);
    defer block.deinit();
    try testing.expectEqual(@as(usize, 3), block.value.len);
    try testing.expectEqualStrings("--x", block.value[1].declaration.name);
    try testing.expectEqualStrings("width", block.value[2].declaration.name);
}

test "limits on size and nesting; deep input does not overflow the stack" {
    var d: Diagnostic = .{};
    try testing.expectError(error.LimitExceeded, parse(.stylesheet, testing.allocator, "a{}", "x", .{ .max_css_bytes = 2 }, &d));
    try testing.expectEqual(diagnostics.Code.limit_css, d.code.?);
    for ([_][]const u8{ "(", "a{", "@m{", "x:f(" }) |piece| {
        const deep = try testing.allocator.alloc(u8, piece.len * 100_000);
        defer testing.allocator.free(deep);
        for (deep, 0..) |*c, i| c.* = piece[i % piece.len];
        try testing.expectError(error.LimitExceeded, parse(.stylesheet, testing.allocator, deep, "x", .{}, null));
        if (parse(.block_contents, testing.allocator, deep, "x", .{}, null)) |ok| {
            var o = ok;
            o.deinit();
            return error.TestExpectedFailure;
        } else |_| {}
    }
}

test "many block-valued declarations parse in linear time" {
    // Quadratic parsing of this would not finish in a test run.
    const piece = "a:{} ";
    const many = try testing.allocator.alloc(u8, piece.len * 100_000);
    defer testing.allocator.free(many);
    for (many, 0..) |*c, i| c.* = piece[i % piece.len];
    var block = try parse(.block_contents, testing.allocator, many, "x", .{}, null);
    block.deinit();
}

test "fuzz: random input never crashes; out of memory leaks nothing" {
    const alphabet = "a1-.{}()[];:!@#\"'\\/* \n+%<>url=\x00\xc3\xa9\xff";
    var prng = std.Random.DefaultPrng.init(0xC55);
    const rnd = prng.random();
    var buf: [96]u8 = undefined;
    for (0..3000) |_| {
        const n = rnd.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        var sheet = try parse(.stylesheet, testing.allocator, buf[0..n], "f", .{}, null);
        sheet.deinit();
        var block = try parse(.block_contents, testing.allocator, buf[0..n], "f", .{}, null);
        block.deinit();
    }
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (parse(.stylesheet, fa.allocator(), "@a b { c: d(\\65) ; e { } }", "o", .{}, null)) |ok| {
            var o = ok;
            o.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}
