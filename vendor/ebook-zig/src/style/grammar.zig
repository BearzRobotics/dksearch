// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Reading the values of the properties whose grammar is more than one word:
//! shadows, images, backgrounds, radii, font settings and the like. Each
//! function returns null for a value that is not valid.

const std = @import("std");
const mem = std.mem;

const css = @import("../css/parser.zig");
const values = @import("values.zig");
const types = @import("types.zig");
const Length = values.Length;
const Units = values.Units;

pub const Error = mem.Allocator.Error;

/// Where results that last are put. Equal lists are kept once.
pub const Sink = struct {
    /// For what is not kept.
    a: mem.Allocator,
    ctx: *anyopaque,
    keep_fn: *const fn (ctx: *anyopaque, bytes: []const u8) Error![]const u8,

    pub fn bytes(s: Sink, b: []const u8) Error![]const u8 {
        if (b.len == 0) return "";
        return s.keep_fn(s.ctx, b);
    }

    /// `items` kept; its elements must not point anywhere that does not last.
    pub fn list(s: Sink, comptime T: type, items: []const T) Error![]const T {
        if (items.len == 0) return &.{};
        const kept = try s.keep_fn(s.ctx, mem.sliceAsBytes(items));
        const pointer: [*]const T = @ptrCast(@alignCast(kept.ptr));
        return pointer[0..items.len];
    }
};

pub fn ident(v: css.Value) ?[]const u8 {
    return if (v == .token and v.token.type == .ident) v.token.value else null;
}

pub fn isSpace(v: css.Value) bool {
    return v == .token and v.token.type == .whitespace;
}

pub fn isComma(v: css.Value) bool {
    return v == .token and v.token.type == .comma;
}

pub fn word(v: css.Value, words: []const []const u8) bool {
    const k = ident(v) orelse return false;
    for (words) |w| if (std.ascii.eqlIgnoreCase(k, w)) return true;
    return false;
}

fn delim(v: css.Value, c: u8) bool {
    return v == .token and v.token.type == .delim and v.token.value.len == 1 and v.token.value[0] == c;
}

/// The values that are not white space, if there are no more than fit.
pub fn nonSpace(list: []const css.Value, buffer: []css.Value) ?[]const css.Value {
    var n: usize = 0;
    for (list) |v| {
        if (isSpace(v)) continue;
        if (n == buffer.len) return null;
        buffer[n] = v;
        n += 1;
    }
    return buffer[0..n];
}

/// The parts of a comma separated list.
pub const Items = struct {
    values: []const css.Value,
    at: usize = 0,
    done: bool = false,

    pub fn next(items: *Items) ?[]const css.Value {
        if (items.done) return null;
        const start = items.at;
        while (items.at < items.values.len) : (items.at += 1) {
            if (isComma(items.values[items.at])) {
                items.at += 1;
                return items.values[start .. items.at - 1];
            }
        }
        items.done = true;
        return items.values[start..];
    }
};

/// Most items a list is read to the end of.
const max_items = 64;

fn color(v: css.Value) ?struct { ?types.Color } {
    if (word(v, &.{"currentcolor"})) return .{null};
    return if (values.color(v)) |c| .{c} else null;
}

/// A length or percentage, not negative where `nonneg`.
pub fn lp(v: css.Value, units: Units, nonneg: bool, percent: bool) ?Length {
    const l = values.length(v, units) orelse return null;
    if (!percent and l != .em) return null;
    if (nonneg and v == .token and v.token.number < 0) return null;
    if (nonneg) switch (l) {
        .em, .percent => |n| if (n < 0) return null,
        .mixed => {},
    };
    return l;
}

fn lengthOnly(v: css.Value, units: Units) ?Length {
    return lp(v, units, false, false);
}

// ---------------------------------------------------------------- text

/// Most bytes of a value kept as text.
const max_text = 8192;

/// The first `max` bytes of `s`, fewer if that would cut a code point: the
/// bytes of a string value are UTF-8 (CSS-7).
pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

/// `bytes` appended, but no more of it than the cap can keep.
fn put(out: *std.ArrayList(u8), a: mem.Allocator, bytes: []const u8) Error!void {
    try out.appendSlice(a, bytes[0..@min(bytes.len, max_text + 1 -| out.items.len)]);
}

/// `list` as text, to at most `max_text` bytes.
pub fn serialize(out: *std.ArrayList(u8), a: mem.Allocator, list: []const css.Value, depth: u32) Error!void {
    for (list) |v| {
        // Nothing past the cap is kept, so nothing past it is read (CSS-15).
        if (out.items.len > max_text) break;
        switch (v) {
            .token => |t| switch (t.type) {
                .whitespace => try out.append(a, ' '),
                .comma => try out.append(a, ','),
                .colon => try out.append(a, ':'),
                .semicolon => try out.append(a, ';'),
                .ident, .delim => try put(out, a, t.value),
                .string => {
                    try out.append(a, '"');
                    for (t.value) |c| {
                        if (out.items.len > max_text) break;
                        if (c == '"' or c == '\\') try out.append(a, '\\');
                        try out.append(a, c);
                    }
                    try out.append(a, '"');
                },
                .number => try put(out, a, t.repr),
                .percentage => {
                    try put(out, a, t.repr);
                    try out.append(a, '%');
                },
                .dimension => {
                    try put(out, a, t.repr);
                    try put(out, a, t.value);
                },
                .hash => {
                    try out.append(a, '#');
                    try put(out, a, t.value);
                },
                .url => {
                    try put(out, a, "url(");
                    try put(out, a, t.value);
                    try out.append(a, ')');
                },
                else => try put(out, a, t.value),
            },
            .group => |g| {
                switch (g.open) {
                    .function => {
                        try put(out, a, g.name);
                        try out.append(a, '(');
                    },
                    .open_square => try out.append(a, '['),
                    .open_curly => try out.append(a, '{'),
                    else => try out.append(a, '('),
                }
                if (depth < 16) try serialize(out, a, g.values, depth + 1);
                try out.append(a, switch (g.open) {
                    .open_square => ']',
                    .open_curly => '}',
                    else => ')',
                });
            },
        }
    }
    if (out.items.len > max_text) out.shrinkRetainingCapacity(utf8Prefix(out.items, max_text).len);
}

/// A value as text, kept.
pub fn text(sink: Sink, list: []const css.Value) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try serialize(&out, sink.a, list, 0);
    return sink.bytes(mem.trim(u8, out.items, " "));
}

// -------------------------------------------------------------- shadows

/// `none`, or comma separated shadows. A text shadow has no spread or inset.
pub fn shadows(list: []const css.Value, units: Units, sink: Sink, is_text: bool) Error!?[]const types.Shadow {
    var buffer: [8]css.Value = undefined;
    if (nonSpace(list, &buffer)) |one| {
        if (one.len == 1 and word(one[0], &.{"none"})) return &.{};
    }
    var out: std.ArrayList(types.Shadow) = .empty;
    var items: Items = .{ .values = list };
    while (items.next()) |item| {
        if (out.items.len == max_items) return null;
        var lengths: [4]Length = undefined;
        var n: usize = 0;
        var shadow_color: ?types.Color = null;
        var have_color = false;
        var inset = false;
        var any = false;
        for (item) |v| {
            if (isSpace(v)) continue;
            any = true;
            if (word(v, &.{"inset"})) {
                if (inset or is_text) return null;
                inset = true;
            } else if (color(v)) |c| {
                if (have_color) return null;
                have_color = true;
                shadow_color = c[0];
            } else if (lengthOnly(v, units)) |l| {
                if (n == lengths.len) return null;
                lengths[n] = l;
                n += 1;
            } else return null;
        }
        if (!any or n < 2 or n > (if (is_text) @as(usize, 3) else 4)) return null;
        if (n >= 3) switch (lengths[2]) {
            .em => |e| if (e < 0) return null,
            else => return null,
        };
        const zero: Length = .{ .em = 0 };
        try out.append(sink.a, .{
            .x = lengths[0],
            .y = lengths[1],
            .blur = if (n > 2) lengths[2] else zero,
            .spread = if (n > 3) lengths[3] else zero,
            .color = shadow_color,
            .inset = inset,
        });
    }
    return try sink.list(types.Shadow, out.items);
}

// --------------------------------------------------------------- images

const gradient_units: Units = .{ .viewport = .{ .width = 1, .height = 1 } };

fn isAngle(v: css.Value) bool {
    return v == .token and v.token.type == .dimension and values.angle(v) != null or (v == .token and v.token.type == .number and v.token.number == 0) or (v == .group and values.angle(v) != null);
}

/// A colour stop: a colour and up to two positions, or a hint (one position).
fn stopValid(item: []const css.Value, hint_ok: bool) bool {
    var buffer: [8]css.Value = undefined;
    const parts = nonSpace(item, &buffer) orelse return false;
    if (parts.len == 0) return false;
    if (parts.len == 1 and lp(parts[0], gradient_units, false, true) != null) return hint_ok;
    if (color(parts[0]) == null) return false;
    if (parts.len > 3) return false;
    for (parts[1..]) |p| if (lp(p, gradient_units, false, true) == null) return false;
    return true;
}

fn gradientValid(g: *const css.Group, kind: types.ImageKind) bool {
    var items: Items = .{ .values = g.values };
    var first = true;
    var stops: usize = 0;
    var last_hint = false;
    while (items.next()) |item| {
        var buffer: [12]css.Value = undefined;
        const parts = nonSpace(item, &buffer) orelse return false;
        if (parts.len == 0) return false;
        if (first) {
            first = false;
            if (configValid(parts, kind)) |is_config| {
                if (is_config) continue;
            } else return false;
        }
        const hint = parts.len == 1 and lp(parts[0], gradient_units, false, true) != null;
        if (!stopValid(item, stops > 0 and !last_hint)) return false;
        if (!hint) stops += 1;
        last_hint = hint;
    }
    return stops >= 2 and !last_hint;
}

/// Whether the first item of a gradient is its configuration: null if it is
/// one that is not valid, false if it is a colour stop.
fn configValid(parts: []const css.Value, kind: types.ImageKind) ?bool {
    switch (kind) {
        .linear_gradient => {
            if (parts.len == 1 and isAngle(parts[0])) return true;
            if (word(parts[0], &.{"to"})) {
                if (parts.len < 2 or parts.len > 3) return null;
                var horizontal = false;
                var vertical = false;
                for (parts[1..]) |p| {
                    if (word(p, &.{ "left", "right" }) and !horizontal) {
                        horizontal = true;
                    } else if (word(p, &.{ "top", "bottom" }) and !vertical) {
                        vertical = true;
                    } else return null;
                }
                return true;
            }
            return false;
        },
        .radial_gradient => {
            var at: usize = 0;
            var shape = false;
            var size_parts: usize = 0;
            var is_circle = false;
            var any = false;
            while (at < parts.len and !word(parts[at], &.{"at"})) : (at += 1) {
                const p = parts[at];
                if (word(p, &.{ "circle", "ellipse" })) {
                    if (shape) return null;
                    shape = true;
                    is_circle = word(p, &.{"circle"});
                } else if (word(p, &.{ "closest-side", "closest-corner", "farthest-side", "farthest-corner" })) {
                    if (size_parts != 0) return null;
                    size_parts = 1;
                } else if (lp(p, gradient_units, true, true) != null) {
                    // `circle` takes one length, no percentage; `ellipse` two.
                    if (size_parts >= 2 or (is_circle and (size_parts >= 1 or p == .token and p.token.type == .percentage))) return null;
                    size_parts += 1;
                } else return if (at == 0 and !any) false else null;
                any = true;
            }
            if (at < parts.len) {
                if (position(parts[at + 1 ..], gradient_units) == null) return null;
                return true;
            }
            if (!any) return false;
            // An ellipse needs both its lengths, or neither.
            return true;
        },
        .conic_gradient => {
            var at: usize = 0;
            if (word(parts[0], &.{"from"})) {
                if (parts.len < 2 or !isAngle(parts[1])) return null;
                at = 2;
            }
            if (at == parts.len) return true;
            if (!word(parts[at], &.{"at"})) return if (at == 0) false else null;
            return if (position(parts[at + 1 ..], gradient_units) != null) true else null;
        },
        else => return false,
    }
}

fn imageOf(v: css.Value, sink: Sink) Error!?types.Image {
    if (v == .token) {
        if (v.token.type != .url) return null;
        return .{ .kind = .url, .text = try sink.bytes(v.token.value) };
    }
    const g = v.group;
    if (g.open != .function) return null;
    if (std.ascii.eqlIgnoreCase(g.name, "url") or std.ascii.eqlIgnoreCase(g.name, "src")) {
        var buffer: [4]css.Value = undefined;
        const args = nonSpace(g.values, &buffer) orelse return null;
        if (args.len == 0 or args[0] != .token or args[0].token.type != .string) return null;
        return .{ .kind = .url, .text = try sink.bytes(args[0].token.value) };
    }
    const kinds = [_]struct { []const u8, types.ImageKind }{
        .{ "linear-gradient", .linear_gradient },           .{ "repeating-linear-gradient", .linear_gradient },
        .{ "-webkit-linear-gradient", .linear_gradient },   .{ "radial-gradient", .radial_gradient },
        .{ "repeating-radial-gradient", .radial_gradient }, .{ "conic-gradient", .conic_gradient },
        .{ "repeating-conic-gradient", .conic_gradient },   .{ "image-set", .other },
        .{ "-webkit-image-set", .other },                   .{ "image", .other },
        .{ "cross-fade", .other },                          .{ "element", .other },
    };
    for (kinds) |k| if (std.ascii.eqlIgnoreCase(g.name, k[0])) {
        if (g.values.len == 0) return null;
        if (k[1] != .other and !gradientValid(g, k[1])) return null;
        return .{ .kind = k[1], .text = try text(sink, &.{v}) };
    };
    return null;
}

/// `none` or one image.
pub fn image(list: []const css.Value, sink: Sink) Error!?types.Image {
    var buffer: [2]css.Value = undefined;
    const one = nonSpace(list, &buffer) orelse return null;
    if (one.len != 1) return null;
    if (word(one[0], &.{"none"})) return .{ .kind = .none, .text = "" };
    return imageOf(one[0], sink);
}

pub fn images(list: []const css.Value, sink: Sink) Error!?[]const types.Image {
    var out: std.ArrayList(types.Image) = .empty;
    var items: Items = .{ .values = list };
    while (items.next()) |item| {
        if (out.items.len == max_items) return null;
        try out.append(sink.a, try image(item, sink) orelse return null);
    }
    return try sink.list(types.Image, out.items);
}

// -------------------------------------------------------- backgrounds

/// One term of a position: a keyword, with the distance from that edge in the
/// three and four value forms, or a length alone.
const Term = struct {
    keyword: enum { none, left, right, top, bottom, center } = .none,
    offset: ?Length = null,

    fn horizontal(t: Term) bool {
        return t.keyword == .left or t.keyword == .right;
    }

    fn vertical(t: Term) bool {
        return t.keyword == .top or t.keyword == .bottom;
    }

    /// Where it puts the edge of the image along its axis.
    fn along(t: Term) Length {
        const off = t.offset orelse return switch (t.keyword) {
            .left, .top => .{ .percent = 0 },
            .right, .bottom => .{ .percent = 100 },
            else => .{ .percent = 50 },
        };
        return switch (t.keyword) {
            .none => off,
            .right, .bottom => sum(.{ .percent = 100 }, off, -1),
            else => off,
        };
    }
};

/// One to four values of the grammar of `background-position` (Backgrounds 3
/// §3.6).
pub fn position(parts: []const css.Value, units: Units) ?types.BackgroundPosition {
    if (parts.len == 0 or parts.len > 4) return null;
    var terms: [2]Term = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < parts.len) {
        if (n == terms.len) return null;
        var t: Term = .{};
        if (ident(parts[i])) |k| {
            const names = [_]struct { []const u8, @TypeOf(t.keyword) }{
                .{ "left", .left }, .{ "right", .right }, .{ "top", .top }, .{ "bottom", .bottom }, .{ "center", .center },
            };
            t.keyword = for (names) |name| {
                if (std.ascii.eqlIgnoreCase(k, name[0])) break name[1];
            } else return null;
            i += 1;
            // With three or four values, a keyword takes the distance after it.
            if (parts.len > 2 and t.keyword != .center and i < parts.len and ident(parts[i]) == null) {
                t.offset = lp(parts[i], units, false, true) orelse return null;
                i += 1;
            }
        } else {
            t.offset = lp(parts[i], units, false, true) orelse return null;
            i += 1;
        }
        terms[n] = t;
        n += 1;
    }
    const center: Term = .{ .keyword = .center };
    var x: Term = undefined;
    var y: Term = undefined;
    if (n == 1) {
        const t = terms[0];
        if (t.vertical()) {
            x = center;
            y = t;
        } else {
            x = t;
            y = center;
        }
    } else {
        const a = terms[0];
        const b = terms[1];
        // Keywords go in either order. A length means the first is across.
        if (a.vertical() or b.horizontal()) {
            if (a.horizontal() or b.vertical() or a.keyword == .none or b.keyword == .none) return null;
            x = b;
            y = a;
        } else {
            x = a;
            y = b;
        }
        // Three or four values name both edges.
        if (parts.len > 2 and (x.keyword == .none or y.keyword == .none)) return null;
    }
    return .{ .x = x.along(), .y = y.along() };
}

fn sum(a: Length, b: Length, sign: f32) Length {
    var percent: f32 = 0;
    var em: f32 = 0;
    for ([_]struct { Length, f32 }{ .{ a, 1 }, .{ b, sign } }) |p| switch (p[0]) {
        .em => |e| em += p[1] * e,
        .percent => |c| percent += p[1] * c,
        .mixed => |m| {
            percent += p[1] * m.percent;
            em += p[1] * m.em;
        },
    };
    if (percent == 0) return .{ .em = em };
    if (em == 0) return .{ .percent = percent };
    return .{ .mixed = .{ .percent = percent, .em = em } };
}

pub fn positions(list: []const css.Value, units: Units, sink: Sink) Error!?[]const types.BackgroundPosition {
    var out: std.ArrayList(types.BackgroundPosition) = .empty;
    var items: Items = .{ .values = list };
    while (items.next()) |item| {
        if (out.items.len == max_items) return null;
        var buffer: [8]css.Value = undefined;
        const parts = nonSpace(item, &buffer) orelse return null;
        try out.append(sink.a, position(parts, units) orelse return null);
    }
    return try sink.list(types.BackgroundPosition, out.items);
}

fn sizeOf(v: css.Value, units: Units) ?struct { ?Length } {
    if (word(v, &.{"auto"})) return .{null};
    return if (lp(v, units, true, true)) |l| .{l} else null;
}

pub fn sizes(list: []const css.Value, units: Units, sink: Sink) Error!?[]const types.BackgroundSize {
    var out: std.ArrayList(types.BackgroundSize) = .empty;
    var items: Items = .{ .values = list };
    while (items.next()) |item| {
        if (out.items.len == max_items) return null;
        var buffer: [4]css.Value = undefined;
        const parts = nonSpace(item, &buffer) orelse return null;
        if (parts.len == 0) return null;
        if (parts.len == 1 and word(parts[0], &.{"cover"})) {
            try out.append(sink.a, .{ .kind = .cover, .width = null, .height = null });
        } else if (parts.len == 1 and word(parts[0], &.{"contain"})) {
            try out.append(sink.a, .{ .kind = .contain, .width = null, .height = null });
        } else if (parts.len <= 2) {
            const w = sizeOf(parts[0], units) orelse return null;
            const h = if (parts.len == 2) sizeOf(parts[1], units) orelse return null else .{null};
            try out.append(sink.a, .{ .kind = .explicit, .width = w[0], .height = h[0] });
        } else return null;
    }
    return try sink.list(types.BackgroundSize, out.items);
}

pub fn repeats(list: []const css.Value, sink: Sink) Error!?[]const types.BackgroundRepeat {
    var out: std.ArrayList(types.BackgroundRepeat) = .empty;
    var items: Items = .{ .values = list };
    while (items.next()) |item| {
        if (out.items.len == max_items) return null;
        var buffer: [4]css.Value = undefined;
        const parts = nonSpace(item, &buffer) orelse return null;
        if (parts.len == 0 or parts.len > 2) return null;
        if (parts.len == 1 and word(parts[0], &.{"repeat-x"})) {
            try out.append(sink.a, .{ .x = .repeat, .y = .no_repeat });
        } else if (parts.len == 1 and word(parts[0], &.{"repeat-y"})) {
            try out.append(sink.a, .{ .x = .no_repeat, .y = .repeat });
        } else {
            const x = enumOf(types.Repeat, parts[0]) orelse return null;
            const y = if (parts.len == 2) enumOf(types.Repeat, parts[1]) orelse return null else x;
            try out.append(sink.a, .{ .x = x, .y = y });
        }
    }
    return try sink.list(types.BackgroundRepeat, out.items);
}

pub fn enumOf(comptime E: type, v: css.Value) ?E {
    const k = ident(v) orelse return null;
    inline for (std.enums.values(E)) |e| {
        const tag = @tagName(e);
        if (k.len == tag.len) {
            var same = true;
            for (k, tag) |a, b| {
                if (std.ascii.toLower(a) != (if (b == '_') @as(u8, '-') else b)) same = false;
            }
            if (same) return e;
        }
    }
    return null;
}

/// A comma separated list of one keyword each.
pub fn enums(comptime E: type, list: []const css.Value, sink: Sink) Error!?[]const E {
    var out: std.ArrayList(E) = .empty;
    var items: Items = .{ .values = list };
    while (items.next()) |item| {
        if (out.items.len == max_items) return null;
        var buffer: [2]css.Value = undefined;
        const one = nonSpace(item, &buffer) orelse return null;
        if (one.len != 1) return null;
        try out.append(sink.a, enumOf(E, one[0]) orelse return null);
    }
    return try sink.list(E, out.items);
}

// -------------------------------------------------------------- borders

/// One or two lengths: the horizontal and vertical radius of a corner.
pub fn radius(list: []const css.Value, units: Units) ?types.Radius {
    var buffer: [4]css.Value = undefined;
    const parts = nonSpace(list, &buffer) orelse return null;
    if (parts.len == 0 or parts.len > 2) return null;
    const h = lp(parts[0], units, true, true) orelse return null;
    const v = if (parts.len == 2) lp(parts[1], units, true, true) orelse return null else h;
    return .{ .h = h, .v = v };
}

// ---------------------------------------------------------------- fonts

pub fn fontSettings(list: []const css.Value, sink: Sink, variation: bool) Error!?[]const types.FontSetting {
    var buffer: [4]css.Value = undefined;
    if (nonSpace(list, &buffer)) |one| {
        if (one.len == 1 and word(one[0], &.{"normal"})) return &.{};
    }
    var out: std.ArrayList(types.FontSetting) = .empty;
    var items: Items = .{ .values = list };
    while (items.next()) |item| {
        if (out.items.len == max_items) return null;
        var parts_buffer: [4]css.Value = undefined;
        const parts = nonSpace(item, &parts_buffer) orelse return null;
        if (parts.len == 0 or parts.len > 2 or parts[0] != .token or parts[0].token.type != .string) return null;
        const tag = parts[0].token.value;
        if (tag.len != 4) return null;
        for (tag) |c| if (c < 0x20 or c > 0x7e) return null;
        var value: f32 = 1;
        if (parts.len == 2) {
            const v = parts[1];
            if (!variation and word(v, &.{"on"})) {
                value = 1;
            } else if (!variation and word(v, &.{"off"})) {
                value = 0;
            } else if (v == .token and v.token.type == .number) {
                if (!variation and (!v.token.integer or v.token.number < 0)) return null;
                value = @floatCast(v.token.number);
            } else return null;
        } else if (variation) return null;
        try out.append(sink.a, .{ .tag = tag[0..4].*, .value = value });
    }
    return try sink.list(types.FontSetting, out.items);
}

/// Each keyword once, from the groups given. The same group twice is invalid.
fn pickGroups(parts: []const css.Value, groups: []const []const []const u8, chosen: []usize) bool {
    var seen: [8]bool = @splat(false);
    for (parts) |v| {
        var found = false;
        for (groups, 0..) |group, g| {
            for (group, 0..) |w, i| {
                if (!word(v, &.{w})) continue;
                if (seen[g]) return false;
                seen[g] = true;
                chosen[g] = i;
                found = true;
            }
        }
        if (!found) return false;
    }
    return true;
}

pub fn ligatures(parts: []const css.Value) ?types.Ligatures {
    var out: types.Ligatures = .{};
    if (parts.len == 1 and word(parts[0], &.{"normal"})) return out;
    if (parts.len == 1 and word(parts[0], &.{"none"})) return .{ .common = false, .contextual = false };
    var chosen: [4]usize = @splat(0);
    const groups = [_][]const []const u8{
        &.{ "common-ligatures", "no-common-ligatures" },
        &.{ "discretionary-ligatures", "no-discretionary-ligatures" },
        &.{ "historical-ligatures", "no-historical-ligatures" },
        &.{ "contextual", "no-contextual" },
    };
    var seen: [4]bool = @splat(false);
    for (parts) |v| {
        var found = false;
        for (groups, 0..) |group, g| {
            for (group, 0..) |w, i| if (word(v, &.{w})) {
                if (seen[g]) return null;
                seen[g] = true;
                chosen[g] = i;
                found = true;
            };
        }
        if (!found) return null;
    }
    if (seen[0]) out.common = chosen[0] == 0;
    if (seen[1]) out.discretionary = chosen[1] == 0;
    if (seen[2]) out.historical = chosen[2] == 0;
    if (seen[3]) out.contextual = chosen[3] == 0;
    return out;
}

pub fn numeric(parts: []const css.Value) ?types.Numeric {
    var out: types.Numeric = .{};
    if (parts.len == 1 and word(parts[0], &.{"normal"})) return out;
    var chosen: [8]usize = @splat(0);
    const groups = [_][]const []const u8{
        &.{ "lining-nums", "oldstyle-nums" },
        &.{ "proportional-nums", "tabular-nums" },
        &.{ "diagonal-fractions", "stacked-fractions" },
        &.{"ordinal"},
        &.{"slashed-zero"},
    };
    var seen: [8]bool = @splat(false);
    for (parts) |v| {
        var found = false;
        for (groups, 0..) |group, g| {
            for (group, 0..) |w, i| if (word(v, &.{w})) {
                if (seen[g]) return null;
                seen[g] = true;
                chosen[g] = i;
                found = true;
            };
        }
        if (!found) return null;
    }
    if (seen[0]) out.figure = if (chosen[0] == 0) .lining else .oldstyle;
    if (seen[1]) out.spacing = if (chosen[1] == 0) .proportional else .tabular;
    if (seen[2]) out.fraction = if (chosen[2] == 0) .diagonal else .stacked;
    out.ordinal = seen[3];
    out.slashed_zero = seen[4];
    return out;
}

pub fn eastAsian(parts: []const css.Value) ?types.EastAsian {
    var out: types.EastAsian = .{};
    if (parts.len == 1 and word(parts[0], &.{"normal"})) return out;
    var chosen: [4]usize = @splat(0);
    const groups = [_][]const []const u8{
        &.{ "jis78", "jis83", "jis90", "jis04", "simplified", "traditional" },
        &.{ "full-width", "proportional-width" },
        &.{"ruby"},
    };
    if (!pickGroups(parts, &groups, &chosen)) return null;
    for (parts) |v| {
        if (word(v, &.{groups[0][0]})) out.variant = .jis78;
        if (word(v, &.{groups[0][1]})) out.variant = .jis83;
        if (word(v, &.{groups[0][2]})) out.variant = .jis90;
        if (word(v, &.{groups[0][3]})) out.variant = .jis04;
        if (word(v, &.{groups[0][4]})) out.variant = .simplified;
        if (word(v, &.{groups[0][5]})) out.variant = .traditional;
        if (word(v, &.{"full-width"})) out.width = .full;
        if (word(v, &.{"proportional-width"})) out.width = .proportional;
        if (word(v, &.{"ruby"})) out.ruby = true;
    }
    return out;
}

pub fn synthesis(parts: []const css.Value) ?types.Synthesis {
    if (parts.len == 1 and word(parts[0], &.{"none"})) return .{ .weight = false, .style = false, .small_caps = false, .position = false };
    var out: types.Synthesis = .{ .weight = false, .style = false, .small_caps = false, .position = false };
    if (parts.len == 0) return null;
    for (parts) |v| {
        if (word(v, &.{"weight"}) and !out.weight) {
            out.weight = true;
        } else if (word(v, &.{"style"}) and !out.style) {
            out.style = true;
        } else if (word(v, &.{"small-caps"}) and !out.small_caps) {
            out.small_caps = true;
        } else if (word(v, &.{"position"}) and !out.position) {
            out.position = true;
        } else return null;
    }
    return out;
}

pub fn hanging(parts: []const css.Value) ?types.Hanging {
    if (parts.len == 1 and word(parts[0], &.{"none"})) return .{};
    var out: types.Hanging = .{};
    if (parts.len == 0) return null;
    var end_seen = false;
    for (parts) |v| {
        if (word(v, &.{"first"}) and !out.first) {
            out.first = true;
        } else if (word(v, &.{"last"}) and !out.last) {
            out.last = true;
        } else if (word(v, &.{"force-end"}) and !end_seen) {
            out.force_end = true;
            end_seen = true;
        } else if (word(v, &.{"allow-end"}) and !end_seen) {
            out.allow_end = true;
            end_seen = true;
        } else return null;
    }
    return out;
}

pub fn underlinePosition(parts: []const css.Value) ?types.UnderlinePosition {
    if (parts.len == 1 and word(parts[0], &.{"auto"})) return .{};
    if (parts.len == 0 or parts.len > 2) return null;
    var out: types.UnderlinePosition = .{};
    var vertical = false;
    var horizontal = false;
    for (parts) |v| {
        if (word(v, &.{"from-font"}) and !horizontal) {
            out.from_font = true;
            horizontal = true;
        } else if (word(v, &.{"under"}) and !horizontal) {
            out.under = true;
            horizontal = true;
        } else if (word(v, &.{"left"}) and !vertical) {
            out.left = true;
            vertical = true;
        } else if (word(v, &.{"right"}) and !vertical) {
            out.right = true;
            vertical = true;
        } else return null;
    }
    return out;
}

pub fn emphasisPosition(parts: []const css.Value) ?types.EmphasisPosition {
    var out: types.EmphasisPosition = .{};
    var side = false;
    var line = false;
    if (parts.len == 0 or parts.len > 2) return null;
    for (parts) |v| {
        if (word(v, &.{"over"}) and !line) {
            out.over = true;
            line = true;
        } else if (word(v, &.{"under"}) and !line) {
            out.over = false;
            line = true;
        } else if (word(v, &.{"right"}) and !side) {
            out.right = true;
            side = true;
        } else if (word(v, &.{"left"}) and !side) {
            out.right = false;
            side = true;
        } else return null;
    }
    // Both are required (Text Decoration 4 §4.2.2), but `over` alone is
    // read by browsers as `over right`.
    return out;
}

pub fn hyphenLimit(parts: []const css.Value) ?types.HyphenLimit {
    var out: types.HyphenLimit = .{};
    if (parts.len == 0 or parts.len > 3) return null;
    const fields = [_]*u16{ &out.word, &out.before, &out.after };
    for (parts, 0..) |v, i| {
        if (word(v, &.{"auto"})) continue;
        if (v != .token or v.token.type != .number or !v.token.integer or v.token.number < 1 or v.token.number > 1000) return null;
        fields[i].* = @intFromFloat(v.token.number);
    }
    return out;
}

/// `auto` as the empty string.
pub fn hyphenCharacter(parts: []const css.Value, sink: Sink) Error!?[]const u8 {
    if (parts.len != 1) return null;
    if (word(parts[0], &.{"auto"})) return "";
    if (parts[0] != .token or parts[0].token.type != .string) return null;
    return try sink.bytes(utf8Prefix(parts[0].token.value, 16));
}

/// `auto`, or a ratio of two positive numbers; the ratio comes out as one
/// number. `auto 3 / 4` is the ratio, too.
pub fn aspectRatio(parts: []const css.Value) ??f32 {
    var ratio: ?f32 = null;
    var auto = false;
    var i: usize = 0;
    while (i < parts.len) {
        const v = parts[i];
        if (word(v, &.{"auto"})) {
            if (auto) return null;
            auto = true;
            i += 1;
        } else if (v == .token and v.token.type == .number and v.token.number >= 0) {
            if (ratio != null) return null;
            var denominator: f64 = 1;
            i += 1;
            if (i + 1 < parts.len and delim(parts[i], '/')) {
                const d = parts[i + 1];
                if (d != .token or d.token.type != .number or d.token.number < 0) return null;
                denominator = d.token.number;
                i += 2;
            }
            ratio = if (denominator == 0 or v.token.number == 0) null else @floatCast(v.token.number / denominator);
            if (ratio == null) return null;
        } else return null;
    }
    if (!auto and ratio == null) return null;
    return ratio;
}
