//! The words written in an SVG drawing (docs/decisions/0118): what stands in its `<text>` and flowed-text boxes, a
//! line for each. Pictures embedded in it are left out before it is read, so a large poster costs little.

const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xmlzig");

const options: xml.Options = .{ .doctype = .skip, .max_depth = 200, .max_attributes = 512, .max_token_bytes = 16 * 1024 * 1024 };
const max_text = 1024 * 1024;

/// `svg` with the contents of every `data:` address removed.
fn withoutData(arena: Allocator, svg: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, svg, search, "data:")) |at| {
        search = at + 5;
        if (at == 0 or (svg[at - 1] != '"' and svg[at - 1] != '\'')) continue;
        const end = std.mem.indexOfScalarPos(u8, svg, search, svg[at - 1]) orelse break;
        try out.appendSlice(arena, svg[from..at]);
        from = end;
        search = end;
    }
    if (from == 0) return svg;
    try out.appendSlice(arena, svg[from..]);
    return out.items;
}

fn newLine(arena: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
}

/// The text of `svg`; what was read before a fault in the file is kept.
pub fn extract(arena: Allocator, svg: []const u8) Allocator.Error![]const u8 {
    var src: std.Io.Reader = .fixed(try withoutData(arena, svg));
    var rd = xml.Reader.init(arena, &src, options, null);
    defer rd.deinit();
    var out: std.ArrayList(u8) = .empty;
    var depth: u32 = 0; // inside a text box
    while (out.items.len < max_text) {
        const ev = rd.next() catch break;
        switch (ev) {
            .start_element => |s| {
                const box = std.mem.eql(u8, s.name.local, "text") or std.mem.eql(u8, s.name.local, "flowRoot");
                if (box or depth > 0) depth += 1;
                if (box) try newLine(arena, &out);
                // Inkscape marks each line of a box.
                for (s.attributes) |a| if (std.mem.eql(u8, a.name.local, "role") and std.mem.eql(u8, a.value, "line")) try newLine(arena, &out);
                if (depth > 0 and std.mem.eql(u8, s.name.local, "flowPara")) try newLine(arena, &out);
            },
            .end_element => if (depth > 0) {
                depth -= 1;
                if (depth == 0) try newLine(arena, &out);
            },
            .text => |t| if (depth > 0) {
                for (t) |c| {
                    const space = c == ' ' or c == '\n' or c == '\r' or c == '\t';
                    if (!space) try out.append(arena, c) else if (out.items.len > 0 and out.items[out.items.len - 1] != ' ' and out.items[out.items.len - 1] != '\n') try out.append(arena, ' ');
                }
            },
            .end_of_document => break,
            else => {},
        }
    }
    try newLine(arena, &out);
    return out.items;
}

const testing = std.testing;

test "the text of a drawing, line by line, pictures left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const svg =
        \\<?xml version="1.0"?>
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:sodipodi="http://sodipodi.sourceforge.net/DTD/sodipodi-0.0.dtd">
        \\<title>not on the drawing</title><image href="data:image/png;base64,AAAA"/>
        \\<text><tspan sodipodi:role="line">The Annunciation</tspan><tspan sodipodi:role="line">(<tspan>Lk</tspan> 1:28)</tspan></text>
        \\<g><text>Hail &amp; rejoice</text></g></svg>
    ;
    try testing.expectEqualStrings("The Annunciation\n(Lk 1:28)\nHail & rejoice\n", try extract(a, svg));
    try testing.expectEqualStrings("", try extract(a, "<svg><text>"));
    try testing.expectEqualStrings("<i href=\"\"/>", try withoutData(a, "<i href=\"data:x;base64,QUJD\"/>"));
}
