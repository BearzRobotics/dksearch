// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The URLs a style sheet refers to: `@import`, `url()` in any value (fonts
//! in `@font-face`, background images and so on; CSS Values 4 §4.5), and the
//! strings that `image-set()` treats as URLs (CSS Images 4).
//!
//! `@namespace url()` names a namespace, not a resource, and is left out.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const parser = @import("parser.zig");

pub const Kind = enum { import, url };

pub const Url = struct {
    kind: Kind,
    /// With CSS escapes resolved; not resolved against any base. Borrows from
    /// the parse result it came from.
    text: []const u8,
};

pub const List = std.ArrayList(Url);

/// Appends the URLs of a parsed style sheet, in order. Recursion is bounded by
/// the nesting limit the parser already enforced.
pub fn fromRules(gpa: Allocator, list: *List, rules: []const parser.Rule) Allocator.Error!void {
    for (rules) |rule| {
        if (rule.kind == .at and std.ascii.eqlIgnoreCase(rule.name, "namespace")) continue;
        if (rule.kind == .at and std.ascii.eqlIgnoreCase(rule.name, "import")) {
            if (importTarget(rule.prelude)) |text| try list.append(gpa, .{ .kind = .import, .text = text });
            continue;
        }
        try fromValues(gpa, list, rule.prelude);
        for (rule.declarations) |d| try fromValues(gpa, list, d.value);
        try fromRules(gpa, list, rule.rules);
    }
}

/// The same for a block's contents, such as a `style` attribute.
pub fn fromItems(gpa: Allocator, list: *List, items: []const parser.Item) Allocator.Error!void {
    for (items) |item| switch (item) {
        .declaration => |d| try fromValues(gpa, list, d.value),
        .rule => |r| try fromRules(gpa, list, &.{r}),
    };
}

fn fromValues(gpa: Allocator, list: *List, values: []const parser.Value) Allocator.Error!void {
    for (values) |v| {
        if (urlOf(v)) |text| {
            try list.append(gpa, .{ .kind = .url, .text = text });
        } else if (v == .group) {
            if (v.group.open == .function and isImageSet(v.group.name)) {
                // `url()` options are found by the recursion below.
                for (v.group.values) |option| {
                    if (option == .token and option.token.type == .string) try list.append(gpa, .{ .kind = .url, .text = option.token.value });
                }
            }
            try fromValues(gpa, list, v.group.values);
        }
    }
}

/// `url(x)` is a token; `url("x")` is a function holding a string.
fn urlOf(v: parser.Value) ?[]const u8 {
    switch (v) {
        .token => |t| return if (t.type == .url) t.value else null,
        .group => |g| {
            if (g.open != .function or !std.ascii.eqlIgnoreCase(g.name, "url")) return null;
            const first = firstSignificant(g.values) orelse return null;
            return if (first == .token and first.token.type == .string) first.token.value else null;
        },
    }
}

fn isImageSet(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "image-set") or std.ascii.eqlIgnoreCase(name, "-webkit-image-set");
}

fn importTarget(prelude: []const parser.Value) ?[]const u8 {
    const first = firstSignificant(prelude) orelse return null;
    if (first == .token and first.token.type == .string) return first.token.value;
    return urlOf(first);
}

fn firstSignificant(values: []const parser.Value) ?parser.Value {
    for (values) |v| if (v != .token or v.token.type != .whitespace) return v;
    return null;
}

const testing = std.testing;

test "imports and urls, wherever they are" {
    var sheet = try parser.parse(.stylesheet, testing.allocator,
        \\@import "a.css"; @import url(b.css) screen;
        \\@namespace svg url(http://www.w3.org/2000/svg);
        \\@font-face { src: url('f.otf') format("opentype"), URL( g.woff ) }
        \\@media print { p { background: no-repeat url(i\.png); x: f(url("j.png")); y: "no.png"; z: image-set("k.png" 1x, url(l.png) type("image/png") 2x) } }
    , "s.css", .{}, null);
    defer sheet.deinit();
    var list: List = .empty;
    defer list.deinit(testing.allocator);
    try fromRules(testing.allocator, &list, sheet.value);
    const want = [_][]const u8{ "a.css", "b.css", "f.otf", "g.woff", "i.png", "j.png", "k.png", "l.png" };
    try testing.expectEqual(want.len, list.items.len);
    for (want, list.items) |w, got| try testing.expectEqualStrings(w, got.text);
    try testing.expectEqual(Kind.import, list.items[1].kind);
    try testing.expectEqual(Kind.url, list.items[2].kind);
}
