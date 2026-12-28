//! A chart drawn in Dia (docs/decisions/0123): the boxes with words in them, and the lines that join one box to
//! another. A `.dia` file is XML, usually gzip-compressed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const xml = @import("xmlzig");

const options: xml.Options = .{ .doctype = .skip, .max_depth = 100, .max_attributes = 64, .max_token_bytes = 1024 * 1024 };
const max_unpacked = 16 * 1024 * 1024;
pub const max_boxes = 500;
const max_lines = 2000;
/// Chart units to a centimetre of the drawing.
const scale = 40.0;

pub const Box = struct { text: []const u8, x: i32, y: i32 };
/// `from` and `to` are places in `Chart.boxes`; the arrow points at `to`.
pub const Arrow = struct { from: u32, to: u32 };
pub const Chart = struct { boxes: []const Box, arrows: []const Arrow };

const Object = struct {
    id: []const u8 = "",
    text: std.ArrayList(u8) = .empty,
    x: f64 = 0,
    y: f64 = 0,
    /// What the line's two ends are tied to.
    ends: [2][]const u8 = .{ "", "" },
    start_arrow: bool = false,
    end_arrow: bool = false,
};

fn unpack(arena: Allocator, data: []const u8) error{ OutOfMemory, NotDia }![]const u8 {
    if (!std.mem.startsWith(u8, data, "\x1f\x8b")) return data;
    var in: std.Io.Reader = .fixed(data);
    const window = try arena.alloc(u8, flate.max_window_len);
    var d = flate.Decompress.init(&in, .gzip, window);
    return d.reader.allocRemaining(arena, .limited(max_unpacked)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotDia,
    };
}

fn attribute(s: anytype, name: []const u8) []const u8 {
    for (s.attributes) |a| if (std.mem.eql(u8, a.name.local, name)) return a.value;
    return "";
}

fn coordinate(text: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(v) and @abs(v) < 100_000) v else null;
}

pub fn parse(arena: Allocator, data: []const u8) error{ OutOfMemory, NotDia }!Chart {
    var src: std.Io.Reader = .fixed(try unpack(arena, data));
    var rd = xml.Reader.init(arena, &src, options, null);
    defer rd.deinit();
    // Objects stand inside one another only as groups, so a stack of those open is enough.
    var open: std.ArrayList(Object) = .empty;
    var done: std.ArrayList(Object) = .empty;
    var depths: std.ArrayList(u32) = .empty;
    var depth: u32 = 0;
    var attr: []const u8 = "";
    var in_string = false;
    var diagram = false;
    while (true) {
        const ev = rd.next() catch break;
        switch (ev) {
            .start_element => |s| {
                depth += 1;
                const name = s.name.local;
                if (std.mem.eql(u8, name, "diagram")) diagram = true;
                if (std.mem.eql(u8, name, "object")) {
                    if (done.items.len + open.items.len >= max_boxes + max_lines) break;
                    try open.append(arena, .{ .id = try arena.dupe(u8, attribute(s, "id")) });
                    try depths.append(arena, depth);
                    continue;
                }
                if (open.items.len == 0) continue;
                const o = &open.items[open.items.len - 1];
                if (std.mem.eql(u8, name, "attribute")) {
                    attr = try arena.dupe(u8, attribute(s, "name"));
                } else if (std.mem.eql(u8, name, "point") and std.mem.eql(u8, attr, "obj_pos")) {
                    const val = attribute(s, "val");
                    const comma = std.mem.indexOfScalar(u8, val, ',') orelse continue;
                    o.x = coordinate(val[0..comma]) orelse 0;
                    o.y = coordinate(val[comma + 1 ..]) orelse 0;
                } else if (std.mem.eql(u8, name, "string") and std.mem.eql(u8, attr, "string")) {
                    in_string = true;
                } else if (std.mem.eql(u8, name, "enum")) {
                    const set = !std.mem.eql(u8, attribute(s, "val"), "0");
                    if (std.mem.eql(u8, attr, "start_arrow")) o.start_arrow = set;
                    if (std.mem.eql(u8, attr, "end_arrow")) o.end_arrow = set;
                } else if (std.mem.eql(u8, name, "connection")) {
                    const handle = attribute(s, "handle");
                    const to = try arena.dupe(u8, attribute(s, "to"));
                    // Handle 0 is where a line starts; any other is its far end.
                    o.ends[if (std.mem.eql(u8, handle, "0")) 0 else 1] = to;
                }
            },
            .end_element => {
                in_string = false;
                if (depths.items.len > 0 and depths.items[depths.items.len - 1] == depth) {
                    _ = depths.pop();
                    try done.append(arena, open.pop().?);
                }
                depth -|= 1;
            },
            .text => |t| if (in_string and open.items.len > 0) {
                const o = &open.items[open.items.len - 1];
                if (o.text.items.len < 4096) try o.text.appendSlice(arena, t[0..@min(t.len, 4096)]);
            },
            .end_of_document => break,
            else => {},
        }
    }
    if (!diagram) return error.NotDia;
    var boxes: std.ArrayList(Box) = .empty;
    var by_id: std.StringHashMapUnmanaged(u32) = .empty;
    var left: f64 = std.math.floatMax(f64);
    var top: f64 = std.math.floatMax(f64);
    var kept: std.ArrayList(Object) = .empty;
    for (done.items) |o| {
        // Dia puts # round every string.
        const words = std.mem.trim(u8, std.mem.trim(u8, o.text.items, "#"), " \t\r\n");
        const line = o.ends[0].len > 0 or o.ends[1].len > 0;
        if (line or words.len == 0 or kept.items.len >= max_boxes) continue;
        var object = o;
        object.text.items = @constCast(words);
        try kept.append(arena, object);
        left = @min(left, o.x);
        top = @min(top, o.y);
    }
    for (kept.items) |o| {
        try by_id.put(arena, o.id, @intCast(boxes.items.len));
        try boxes.append(arena, .{ .text = o.text.items, .x = 30 + @as(i32, @intFromFloat(@min((o.x - left) * scale, 90_000))), .y = 30 + @as(i32, @intFromFloat(@min((o.y - top) * scale, 90_000))) });
    }
    var arrows: std.ArrayList(Arrow) = .empty;
    for (done.items) |o| {
        const a = by_id.get(o.ends[0]) orelse continue;
        const b = by_id.get(o.ends[1]) orelse continue;
        if (a == b or arrows.items.len >= max_lines) continue;
        // A line with an arrowhead only at its start points back to where it began.
        try arrows.append(arena, if (o.start_arrow and !o.end_arrow) .{ .from = b, .to = a } else .{ .from = a, .to = b });
    }
    return .{ .boxes = boxes.items, .arrows = arrows.items };
}

const test_chart =
    \\<?xml version="1.0"?>
    \\<dia:diagram xmlns:dia="http://www.lysator.liu.se/~alla/dia/">
    \\<dia:layer name="B" visible="true">
    \\<dia:object type="Flowchart - Box" version="0" id="O0">
    \\<dia:attribute name="obj_pos"><dia:point val="2,1"/></dia:attribute>
    \\<dia:attribute name="text"><dia:composite type="text"><dia:attribute name="string"><dia:string>#A v. B
    \\1 U.S. 1#</dia:string></dia:attribute></dia:composite></dia:attribute>
    \\</dia:object>
    \\<dia:group><dia:object type="Flowchart - Box" version="0" id="O1">
    \\<dia:attribute name="obj_pos"><dia:point val="2,4"/></dia:attribute>
    \\<dia:attribute name="text"><dia:composite type="text"><dia:attribute name="string"><dia:string>#Crandall &amp; Nevada#</dia:string></dia:attribute></dia:composite></dia:attribute>
    \\</dia:object></dia:group>
    \\<dia:object type="Standard - Line" version="0" id="O2">
    \\<dia:attribute name="end_arrow"><dia:enum val="22"/></dia:attribute>
    \\<dia:connections><dia:connection handle="0" to="O0" connection="6"/><dia:connection handle="1" to="O1" connection="1"/></dia:connections>
    \\</dia:object>
    \\</dia:layer></dia:diagram>
;

test "the boxes and arrows of a Dia chart, packed or not; anything else is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chart = try parse(a, test_chart);
    try std.testing.expectEqual(@as(usize, 2), chart.boxes.len);
    try std.testing.expectEqualStrings("A v. B\n1 U.S. 1", chart.boxes[0].text);
    try std.testing.expectEqualStrings("Crandall & Nevada", chart.boxes[1].text);
    try std.testing.expect(chart.boxes[1].y > chart.boxes[0].y);
    try std.testing.expectEqualDeep(Arrow{ .from = 0, .to = 1 }, chart.arrows[0]);
    try std.testing.expectError(error.NotDia, parse(a, "<svg/>"));
    try std.testing.expectError(error.NotDia, parse(a, "\x1f\x8bnot really"));
}
