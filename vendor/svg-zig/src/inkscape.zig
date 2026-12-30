// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What Inkscape adds to SVG that an editor wants to work with: layers, object labels, and shape hints.
//! Inkscape's own format is plain SVG with attributes in its namespaces, so everything else is read and kept as is.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const Element = dom.Element;
const css = @import("css.zig");

/// A layer is a group marked `inkscape:groupmode="layer"`.
pub fn isLayer(e: *const Element) bool {
    if (e.tag() != .g) return false;
    return std.mem.eql(u8, e.getNs(dom.ns.inkscape, "groupmode") orelse return false, "layer");
}

/// The name Inkscape shows: `inkscape:label`, else the id.
pub fn label(e: *const Element) []const u8 {
    return e.getNs(dom.ns.inkscape, "label") orelse e.get("id") orelse "";
}

/// Every layer, outermost first, in document order: the order they are painted. The caller frees the slice.
pub fn layers(gpa: Allocator, document: *dom.Document) Allocator.Error![]*Element {
    var out: std.ArrayList(*Element) = .empty;
    errdefer out.deinit(gpa);
    var walker = document.root.walk(gpa);
    defer walker.deinit();
    while (try walker.next()) |e| if (isLayer(e)) try out.append(gpa, e);
    return out.toOwnedSlice(gpa);
}

pub fn isVisible(arena: Allocator, layer: *const Element) Allocator.Error!bool {
    var display: []const u8 = layer.get("display") orelse "";
    if (layer.get("style")) |s| for (try css.declarations(arena, s)) |d| {
        if (std.mem.eql(u8, d.name, "display")) display = d.value;
    };
    return !std.mem.eql(u8, display, "none");
}

/// Hides or shows a layer the way Inkscape does, in its `style`.
pub fn setVisible(gpa: Allocator, layer: *Element, visible: bool) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    if (layer.get("style")) |s| for (try css.declarations(a, s)) |d| {
        if (std.mem.eql(u8, d.name, "display")) continue;
        try out.print(a, "{s}:{s}{s};", .{ d.name, d.value, if (d.important) " !important" else "" });
    };
    try out.appendSlice(a, if (visible) "display:inline" else "display:none");
    _ = layer.unset("display");
    try layer.set("style", out.items);
}

/// Adds an empty layer on top, declaring the namespace if the document has not.
pub fn addLayer(document: *dom.Document, name: []const u8) (Allocator.Error || error{WouldLoop})!*Element {
    try document.declareNamespace("inkscape", dom.ns.inkscape);
    const g = try document.createElement("g");
    try document.root.appendChild(g);
    try g.set("inkscape:groupmode", "layer");
    try g.set("inkscape:label", name);
    return g;
}

test "layers are found, added and hidden" {
    const gpa = std.testing.allocator;
    const doc = try dom.Document.parse(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape"><g inkscape:groupmode="layer" inkscape:label="Back" id="l1" style="opacity:1;display:none"/><g id="plain"/></svg>
    , .{}, null);
    defer doc.destroy();
    const top = try addLayer(doc, "Text");
    const all = try layers(gpa, doc);
    defer gpa.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("Back", label(all[0]));
    try std.testing.expectEqualStrings("Text", label(all[1]));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expect(!try isVisible(arena.allocator(), all[0]));
    try setVisible(gpa, all[0], true);
    try std.testing.expect(try isVisible(arena.allocator(), all[0]));
    try std.testing.expectEqualStrings("opacity:1;display:inline", all[0].get("style").?);
    try setVisible(gpa, top, false);
    try std.testing.expectEqualStrings("display:none", top.get("style").?);
}
