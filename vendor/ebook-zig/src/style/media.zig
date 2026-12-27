// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Media queries (Media Queries Level 4) as far as book style sheets use them:
//! media types, `not`, `only`, `and`, `or`, and the `width`, `height` and
//! `orientation` features. A reader is a `screen`; every other media type,
//! Amazon's `amzn-*` among them, is false. A feature that is not known, or
//! that needs a viewport when none was given, is "unknown", which `not` does
//! not turn into a match (§3.1). The range forms (`width >= 30em`) are not
//! read.

const std = @import("std");

const css = @import("../css/parser.zig");

/// The size of the area a book is laid out into, in CSS pixels.
pub const Viewport = struct { width: f32, height: f32 };

/// Longer than this, or nested deeper, and a query does not match.
const max_parts = 32;
const max_depth = 8;

/// Ordered, so that `and` is the lesser and `or` the greater.
const Truth = enum(u2) {
    no,
    unknown,
    yes,

    fn both(a: Truth, b: Truth) Truth {
        return @fromBackingInt(@min(@backingInt(a), @backingInt(b)));
    }

    fn either(a: Truth, b: Truth) Truth {
        return @fromBackingInt(@max(@backingInt(a), @backingInt(b)));
    }

    fn negated(a: Truth) Truth {
        return @fromBackingInt(2 - @backingInt(a));
    }
};

const Malformed = error{Malformed};

/// Whether a media query list matches. An empty list does.
pub fn matches(list: []const css.Value, viewport: ?Viewport) bool {
    var start: usize = 0;
    var i: usize = 0;
    var any = false;
    while (i <= list.len) : (i += 1) {
        if (i < list.len and !(list[i] == .token and list[i].token.type == .comma)) continue;
        var parts: [max_parts]css.Value = undefined;
        const n = significant(list[start..i], &parts);
        // Nothing at all is `all`; nothing between commas matches nothing.
        if (n == 0 and start == 0 and i == list.len) return true;
        start = i + 1;
        const truth = query(parts[0 .. n orelse continue], viewport) catch continue;
        any = any or truth == .yes;
    }
    return any;
}

/// The values that are not white space; null if there are too many.
fn significant(values: []const css.Value, out: *[max_parts]css.Value) ?usize {
    var n: usize = 0;
    for (values) |v| {
        if (v == .token and v.token.type == .whitespace) continue;
        if (n == out.len) return null;
        out[n] = v;
        n += 1;
    }
    return n;
}

fn ident(v: css.Value) ?[]const u8 {
    return if (v == .token and v.token.type == .ident) v.token.value else null;
}

fn is(v: css.Value, word: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ident(v) orelse return false, word);
}

fn query(parts: []const css.Value, viewport: ?Viewport) Malformed!Truth {
    if (parts.len == 0) return error.Malformed;
    var i: usize = 0;
    var inverted = false;
    if (parts.len > 1 and ident(parts[1]) != null and (is(parts[0], "not") or is(parts[0], "only"))) {
        inverted = is(parts[0], "not");
        i = 1;
    }
    // Without a media type it is a condition.
    const kind = ident(parts[i]) orelse return condition(parts[i..], viewport, 0);
    if (is(parts[i], "not")) return condition(parts[i..], viewport, 0);
    for ([_][]const u8{ "and", "or", "only", "layer" }) |reserved| {
        if (is(parts[i], reserved)) return error.Malformed;
    }
    var truth: Truth = if (std.ascii.eqlIgnoreCase(kind, "all") or std.ascii.eqlIgnoreCase(kind, "screen")) .yes else .no;
    i += 1;
    while (i < parts.len) {
        if (!is(parts[i], "and") or i + 1 >= parts.len) return error.Malformed;
        i += 1;
        const negate = is(parts[i], "not");
        if (negate) i += 1;
        if (i >= parts.len) return error.Malformed;
        const operand = try inParens(parts[i], viewport, 0);
        truth = truth.both(if (negate) operand.negated() else operand);
        i += 1;
    }
    return if (inverted) truth.negated() else truth;
}

fn condition(parts: []const css.Value, viewport: ?Viewport, depth: u32) Malformed!Truth {
    if (parts.len == 0) return error.Malformed;
    if (is(parts[0], "not")) {
        if (parts.len != 2) return error.Malformed;
        return (try inParens(parts[1], viewport, depth)).negated();
    }
    var truth = try inParens(parts[0], viewport, depth);
    if (parts.len == 1) return truth;
    const conjunction = is(parts[1], "and");
    if (parts.len % 2 == 0) return error.Malformed;
    var i: usize = 1;
    while (i < parts.len) : (i += 2) {
        // One of the two, all the way along.
        if (!is(parts[i], if (conjunction) "and" else "or")) return error.Malformed;
        const operand = try inParens(parts[i + 1], viewport, depth);
        truth = if (conjunction) truth.both(operand) else truth.either(operand);
    }
    return truth;
}

fn inParens(v: css.Value, viewport: ?Viewport, depth: u32) Malformed!Truth {
    if (v != .group or depth >= max_depth) return error.Malformed;
    // A function here is something a later level may define.
    if (v.group.open == .function) return .unknown;
    if (v.group.open != .open_paren) return error.Malformed;
    var parts: [max_parts]css.Value = undefined;
    const n = significant(v.group.values, &parts) orelse return error.Malformed;
    if (n == 0) return error.Malformed;
    if (parts[0] == .group or is(parts[0], "not")) return condition(parts[0..n], viewport, depth + 1);
    return feature(parts[0..n], viewport);
}

fn feature(parts: []const css.Value, viewport: ?Viewport) Truth {
    const view = viewport orelse return .unknown;
    if (parts.len != 3 or parts[1] != .token or parts[1].token.type != .colon) return .unknown;
    const name = ident(parts[0]) orelse return .unknown;
    const value = parts[2];
    if (std.ascii.eqlIgnoreCase(name, "orientation")) {
        const portrait = view.height >= view.width;
        if (is(value, "portrait")) return if (portrait) .yes else .no;
        if (is(value, "landscape")) return if (portrait) .no else .yes;
        return .unknown;
    }
    var dimension = name;
    var bound: enum { exact, min, max } = .exact;
    if (std.ascii.startsWithIgnoreCase(name, "min-")) bound = .min;
    if (std.ascii.startsWithIgnoreCase(name, "max-")) bound = .max;
    if (bound != .exact) dimension = name[4..];
    const have: f64 = if (std.ascii.eqlIgnoreCase(dimension, "width"))
        view.width
    else if (std.ascii.eqlIgnoreCase(dimension, "height"))
        view.height
    else
        return .unknown;
    const wanted = pixels(value) orelse return .unknown;
    const met = switch (bound) {
        .exact => have == wanted,
        .min => have >= wanted,
        .max => have <= wanted,
    };
    return if (met) .yes else .no;
}

/// An absolute length, or one in ems of the initial 16px.
fn pixels(v: css.Value) ?f64 {
    if (v != .token) return null;
    const t = v.token;
    if (t.type == .number) return if (t.number == 0) 0 else null;
    if (t.type != .dimension) return null;
    const units = [_]struct { []const u8, f64 }{
        .{ "px", 1 },  .{ "em", 16 }, .{ "rem", 16 },         .{ "pt", 4.0 / 3.0 },
        .{ "pc", 16 }, .{ "in", 96 }, .{ "cm", 96.0 / 2.54 }, .{ "mm", 9.6 / 2.54 },
    };
    for (units) |u| if (std.ascii.eqlIgnoreCase(t.value, u[0])) return t.number * u[1];
    return null;
}

test "media queries" {
    const testing = std.testing;
    const view: Viewport = .{ .width = 600, .height = 800 };
    const cases = [_]struct { []const u8, ?Viewport, bool }{
        .{ "", null, true },
        .{ "screen", null, true },
        .{ "ALL", null, true },
        .{ "print", null, false },
        .{ "print, screen", null, true },
        .{ "amzn-kf8", null, false },
        .{ "not amzn-kf8", null, true },
        .{ "not screen", null, false },
        .{ "only screen", null, true },
        .{ "screen and (min-width: 400px)", null, false },
        .{ "screen and (min-width: 400px)", view, true },
        .{ "screen and (max-width: 400px)", view, false },
        .{ "(min-width: 30em) and (orientation: portrait)", view, true },
        .{ "(orientation: landscape) or (height: 800px)", view, true },
        .{ "not (min-width: 400px)", view, false },
        .{ "not (min-width: 400px)", null, false },
        .{ "not screen and (device-width: 1px)", view, false },
        .{ "not print and (device-width: 1px)", view, true },
        .{ "screen and not (min-width: 900px)", view, true },
        .{ "((min-width: 1px) and (max-width: 900px))", view, true },
        .{ "screen and", view, false },
        .{ "screen or (width: 600px)", view, false },
        .{ "(width: 600px) and (width: 600px) or (width: 600px)", view, false },
        .{ "and", view, false },
        .{ ",", view, false },
        .{ "(((((((((((width: 600px)))))))))))", view, false },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "@media {s}{{}}", .{case[0]});
        var sheet = try css.parse(.stylesheet, testing.allocator, text, "", .{}, null);
        defer sheet.deinit();
        testing.expectEqual(case[2], matches(sheet.value[0].prelude, case[1])) catch |err| {
            std.debug.print("query: {s}\n", .{case[0]});
            return err;
        };
    }
}
