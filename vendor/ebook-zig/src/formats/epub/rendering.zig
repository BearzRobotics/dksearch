// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! How the package asks for each spine item to be presented: EPUB 3.3 §8.2
//! (fixed layouts). This reports the request; nothing is rendered.

const std = @import("std");
const mem = std.mem;

const package = @import("package.zig");

const rendition = "http://www.idpf.org/vocab/rendition/#";

pub const Layout = enum { reflowable, pre_paginated };
pub const Orientation = enum { auto, landscape, portrait };
pub const Spread = enum { auto, none, landscape, portrait, both };
/// Which slot of a two-page spread the item asks for.
pub const Placement = enum { left, right, center };

pub const Presentation = struct {
    layout: Layout = .reflowable,
    orientation: Orientation = .auto,
    spread: Spread = .auto,
    placement: ?Placement = null,
};

/// The package-wide settings. Unknown values leave the default.
pub fn global(pkg: *const package.Package) Presentation {
    var p: Presentation = .{};
    if (first(pkg, "layout")) |v| {
        if (mem.eql(u8, v, "pre-paginated")) p.layout = .pre_paginated;
    }
    if (first(pkg, "orientation")) |v| p.orientation = std.meta.stringToEnum(Orientation, v) orelse .auto;
    if (first(pkg, "spread")) |v| p.spread = std.meta.stringToEnum(Spread, v) orelse .auto;
    return p;
}

/// The settings for one spine item: the global ones with its overrides. Of
/// conflicting overrides the first counts (EPUB RS 3.3, spine overrides).
pub fn of(pkg: *const package.Package, itemref: *const package.Itemref) Presentation {
    return override(global(pkg), pkg, itemref);
}

/// Like `of`, for a caller going through the whole spine: `global` reads all
/// the metadata, so get it once.
pub fn override(base: Presentation, pkg: *const package.Package, itemref: *const package.Itemref) Presentation {
    var p = base;
    var layout: ?Layout = null;
    var orientation: ?Orientation = null;
    var spread: ?Spread = null;
    var tokens = mem.tokenizeAny(u8, itemref.properties, " \t\r\n");
    while (tokens.next()) |token| {
        // The two properties that also exist without the prefix.
        if (mem.eql(u8, token, "page-spread-left")) p.placement = p.placement orelse .left;
        if (mem.eql(u8, token, "page-spread-right")) p.placement = p.placement orelse .right;
        const name = pkg.referenceIn(token, rendition) orelse continue;
        if (mem.eql(u8, name, "layout-pre-paginated")) layout = layout orelse .pre_paginated;
        if (mem.eql(u8, name, "layout-reflowable")) layout = layout orelse .reflowable;
        orientation = orientation orelse suffix(Orientation, name, "orientation-");
        spread = spread orelse suffix(Spread, name, "spread-");
        p.placement = p.placement orelse suffix(Placement, name, "page-spread-");
    }
    if (layout) |v| p.layout = v;
    if (orientation) |v| p.orientation = v;
    if (spread) |v| p.spread = v;
    return p;
}

fn first(pkg: *const package.Package, name: []const u8) ?[]const u8 {
    var it = pkg.statements(rendition, name);
    return it.next();
}

fn suffix(comptime E: type, name: []const u8, prefix: []const u8) ?E {
    if (!mem.startsWith(u8, name, prefix)) return null;
    return std.meta.stringToEnum(E, name[prefix.len..]);
}

const testing = std.testing;

test "global settings and itemref overrides" {
    var pkg = try package.Package.parse(testing.allocator,
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        \\<metadata>
        \\ <meta property="rendition:layout"> pre-paginated </meta>
        \\ <meta property="rendition:spread">landscape</meta>
        \\</metadata><manifest/><spine>
        \\ <itemref idref="a"/>
        \\ <itemref idref="b" properties="rendition:layout-reflowable rendition:orientation-portrait page-spread-left"/>
        \\ <itemref idref="c" properties="rendition:spread-none rendition:page-spread-center"/>
        \\ <itemref idref="d" properties="rendition:layout-reflowable rendition:layout-pre-paginated"/>
        \\</spine></package>
    , "p.opf", .{}, null);
    defer pkg.deinit();
    try testing.expectEqual(Presentation{ .layout = .pre_paginated, .spread = .landscape }, of(&pkg, &pkg.spine[0]));
    try testing.expectEqual(Presentation{ .orientation = .portrait, .spread = .landscape, .placement = .left }, of(&pkg, &pkg.spine[1]));
    try testing.expectEqual(Presentation{ .layout = .pre_paginated, .spread = .none, .placement = .center }, of(&pkg, &pkg.spine[2]));
    try testing.expectEqual(Layout.reflowable, of(&pkg, &pkg.spine[3]).layout);
}
