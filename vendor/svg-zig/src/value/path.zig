// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Path data, the `d` attribute (SVG 1.1 section 8.3; SVG 2 chapter 9).
//!
//! `Data` holds the commands as written, for editing and writing back. `Outline` is the same shape reduced to
//! absolute moves, lines, cubic curves and closes, for measuring and drawing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Scanner = @import("scan.zig").Scanner;
const transform = @import("transform.zig");
pub const Point = transform.Point;
pub const Matrix = transform.Matrix;

/// One command with its numbers. `command` is the letter as written: lower case is relative.
pub const Segment = struct {
    command: u8,
    v: [7]f64 = @splat(0),

    /// How many numbers the command takes, or null if it is not one.
    pub fn arity(command: u8) ?usize {
        return switch (std.ascii.toUpper(command)) {
            'Z' => 0,
            'H', 'V' => 1,
            'M', 'L', 'T' => 2,
            'S', 'Q' => 4,
            'C' => 6,
            'A' => 7,
            else => null,
        };
    }
};

pub const Data = struct {
    segments: []const Segment,
    /// False when reading stopped at a fault. SVG draws a path up to its first error, so `segments` holds that much.
    complete: bool,

    pub fn parse(gpa: Allocator, text: []const u8) Allocator.Error!Data {
        var list: std.ArrayList(Segment) = .empty;
        errdefer list.deinit(gpa);
        var s: Scanner = .{ .text = text };
        s.space();
        var complete = true;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, text, " \t\r\n"), "none")) return .{ .segments = &.{}, .complete = true };
        reading: while (!s.done()) {
            var command = s.peek();
            const count = Segment.arity(command) orelse {
                complete = false;
                break;
            };
            // A path begins with a move.
            if (list.items.len == 0 and command != 'M' and command != 'm') {
                complete = false;
                break;
            }
            s.at += 1;
            s.space();
            if (count == 0) {
                try list.append(gpa, .{ .command = command });
                _ = s.separator();
                continue;
            }
            // The numbers may repeat for further commands of the same kind.
            while (true) {
                var segment: Segment = .{ .command = command };
                for (0..count) |i| {
                    if (i > 0) _ = s.separator();
                    // The two flags of an arc are single digits and may run into what follows.
                    const flag = (command == 'A' or command == 'a') and (i == 3 or i == 4);
                    segment.v[i] = if (flag) blk: {
                        if (s.eat('0')) break :blk 0;
                        if (s.eat('1')) break :blk 1;
                        complete = false;
                        break :reading;
                    } else s.number() orelse {
                        complete = false;
                        break :reading;
                    };
                }
                try list.append(gpa, segment);
                // Pairs after a move are lines.
                if (command == 'M') command = 'L';
                if (command == 'm') command = 'l';
                const comma = s.separator();
                const more = s.peek() == '+' or s.peek() == '-' or s.peek() == '.' or std.ascii.isDigit(s.peek());
                if (!more) {
                    if (comma) {
                        complete = false;
                        break :reading;
                    }
                    break;
                }
            }
        }
        return .{ .segments = try list.toOwnedSlice(gpa), .complete = complete };
    }

    pub fn deinit(self: Data, gpa: Allocator) void {
        gpa.free(self.segments);
    }

    /// Writes the data in a compact form that reads back the same.
    pub fn format(self: Data, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var last: u8 = 0;
        for (self.segments, 0..) |segment, i| {
            const c = segment.command;
            // A repeated command needs no letter, except that pairs after a move would be read as lines.
            const implied = (c == last and c != 'M' and c != 'm' and c != 'Z' and c != 'z') or
                (last == 'M' and c == 'L') or (last == 'm' and c == 'l');
            if (!implied) {
                if (i > 0) try w.writeByte(' ');
                try w.writeByte(c);
            }
            for (segment.v[0..Segment.arity(c).?], 0..) |n, k| {
                if (k > 0 or implied) try w.writeByte(' ');
                try w.print("{d}", .{n});
            }
            last = c;
        }
    }
};

pub const Verb = enum {
    move,
    line,
    cubic,
    close,

    pub fn points(self: Verb) usize {
        return switch (self) {
            .move, .line => 1,
            .cubic => 3,
            .close => 0,
        };
    }
};

/// Where a marker goes and which way the path runs there.
pub const Vertex = struct { at: Point, in: Point, out: Point };

pub const Box = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,

    pub const none: Box = .{ .x0 = std.math.inf(f64), .y0 = std.math.inf(f64), .x1 = -std.math.inf(f64), .y1 = -std.math.inf(f64) };

    pub fn isEmpty(self: Box) bool {
        return self.x0 > self.x1 or self.y0 > self.y1;
    }
    pub fn width(self: Box) f64 {
        return @max(0, self.x1 - self.x0);
    }
    pub fn height(self: Box) f64 {
        return @max(0, self.y1 - self.y0);
    }
    pub fn add(self: *Box, p: Point) void {
        self.x0 = @min(self.x0, p.x);
        self.y0 = @min(self.y0, p.y);
        self.x1 = @max(self.x1, p.x);
        self.y1 = @max(self.y1, p.y);
    }
    pub fn merge(self: *Box, o: Box) void {
        if (o.isEmpty()) return;
        self.add(.{ .x = o.x0, .y = o.y0 });
        self.add(.{ .x = o.x1, .y = o.y1 });
    }
};

/// A shape as absolute moves, lines, cubics and closes.
pub const Outline = struct {
    gpa: Allocator,
    verbs: std.ArrayList(Verb) = .empty,
    points: std.ArrayList(Point) = .empty,
    /// The vertices of the path as written: where markers go. An arc is one command, so its inner joins are not here.
    marks: std.ArrayList(Mark) = .empty,
    start: Point = .{ .x = 0, .y = 0 },
    current: Point = .{ .x = 0, .y = 0 },
    open: bool = false,

    pub const Mark = struct { verb_end: u32, at: Point };

    pub fn init(gpa: Allocator) Outline {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Outline) void {
        self.verbs.deinit(self.gpa);
        self.points.deinit(self.gpa);
        self.marks.deinit(self.gpa);
    }

    fn mark(self: *Outline) Allocator.Error!void {
        try self.marks.append(self.gpa, .{ .verb_end = @intCast(self.verbs.items.len), .at = self.current });
    }

    fn reopen(self: *Outline) Allocator.Error!void {
        // Drawing after a close starts a new subpath where the last one started.
        if (self.open) return;
        try self.verbs.append(self.gpa, .move);
        try self.points.append(self.gpa, self.current);
        self.open = true;
    }

    pub fn moveTo(self: *Outline, p: Point) Allocator.Error!void {
        try self.verbs.append(self.gpa, .move);
        try self.points.append(self.gpa, p);
        self.start = p;
        self.current = p;
        self.open = true;
        try self.mark();
    }

    fn rawLine(self: *Outline, p: Point) Allocator.Error!void {
        try self.reopen();
        try self.verbs.append(self.gpa, .line);
        try self.points.append(self.gpa, p);
        self.current = p;
    }

    pub fn lineTo(self: *Outline, p: Point) Allocator.Error!void {
        try self.rawLine(p);
        try self.mark();
    }

    fn rawCubic(self: *Outline, c1: Point, c2: Point, p: Point) Allocator.Error!void {
        try self.reopen();
        try self.verbs.append(self.gpa, .cubic);
        try self.points.appendSlice(self.gpa, &.{ c1, c2, p });
        self.current = p;
    }

    pub fn cubicTo(self: *Outline, c1: Point, c2: Point, p: Point) Allocator.Error!void {
        try self.rawCubic(c1, c2, p);
        try self.mark();
    }

    pub fn quadTo(self: *Outline, c: Point, p: Point) Allocator.Error!void {
        const from = self.current;
        try self.cubicTo(from.lerp(c, 2.0 / 3.0), p.lerp(c, 2.0 / 3.0), p);
    }

    pub fn close(self: *Outline) Allocator.Error!void {
        if (self.verbs.items.len == 0) return;
        try self.verbs.append(self.gpa, .close);
        self.current = self.start;
        self.open = false;
        try self.mark();
    }

    /// An elliptical arc from the current point (SVG 1.1 appendix F.6). `rotation` is in degrees.
    pub fn arcTo(self: *Outline, rx_in: f64, ry_in: f64, rotation: f64, large: bool, sweep: bool, to: Point) Allocator.Error!void {
        const from = self.current;
        if (from.x == to.x and from.y == to.y) return;
        var rx = @abs(rx_in);
        var ry = @abs(ry_in);
        if (rx == 0 or ry == 0) return self.lineTo(to);
        const phi = std.math.degreesToRadians(rotation);
        const cos = @cos(phi);
        const sin = @sin(phi);
        const half = from.sub(to).scale(0.5);
        const x1 = cos * half.x + sin * half.y;
        const y1 = -sin * half.x + cos * half.y;
        // Radii too small to reach are scaled up.
        const lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry);
        if (lambda > 1) {
            const k = @sqrt(lambda);
            rx *= k;
            ry *= k;
        }
        const denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1;
        var coefficient = @sqrt(@max(0, (rx * rx * ry * ry - denominator) / denominator));
        if (large == sweep) coefficient = -coefficient;
        const cx1 = coefficient * rx * y1 / ry;
        const cy1 = -coefficient * ry * x1 / rx;
        const middle = from.add(to).scale(0.5);
        const center: Point = .{ .x = cos * cx1 - sin * cy1 + middle.x, .y = sin * cx1 + cos * cy1 + middle.y };
        const theta = std.math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx);
        var delta = std.math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - theta;
        if (sweep and delta < 0) delta += std.math.tau;
        if (!sweep and delta > 0) delta -= std.math.tau;
        if (!std.math.isFinite(delta) or !std.math.isFinite(theta)) return self.lineTo(to);

        // Each piece of a quarter turn or less becomes one cubic.
        const pieces: usize = @intFromFloat(std.math.clamp(@ceil(@abs(delta) / (std.math.pi / 2.0) - 1e-9), 1, 4));
        const step = delta / @as(f64, @floatFromInt(pieces));
        const handle = 4.0 / 3.0 * @tan(step / 4);
        const at = struct {
            fn point(c: Point, x: f64, y: f64, cos_: f64, sin_: f64) Point {
                return .{ .x = c.x + cos_ * x - sin_ * y, .y = c.y + sin_ * x + cos_ * y };
            }
        }.point;
        var angle = theta;
        for (0..pieces) |i| {
            const next = angle + step;
            const c1 = at(center, rx * (@cos(angle) - handle * @sin(angle)), ry * (@sin(angle) + handle * @cos(angle)), cos, sin);
            const c2 = at(center, rx * (@cos(next) + handle * @sin(next)), ry * (@sin(next) - handle * @cos(next)), cos, sin);
            const end = if (i + 1 == pieces) to else at(center, rx * @cos(next), ry * @sin(next), cos, sin);
            try self.rawCubic(c1, c2, end);
            angle = next;
        }
        try self.mark();
    }

    /// Adds the shape the commands describe.
    pub fn addData(self: *Outline, data: Data) Allocator.Error!void {
        // The control point a following S or T reflects.
        var cubic_control: ?Point = null;
        var quad_control: ?Point = null;
        for (data.segments) |segment| {
            const relative = std.ascii.isLower(segment.command);
            const v = &segment.v;
            const base: Point = if (relative) self.current else .{ .x = 0, .y = 0 };
            const p = struct {
                fn f(b: Point, x: f64, y: f64) Point {
                    return .{ .x = b.x + x, .y = b.y + y };
                }
            }.f;
            var next_cubic: ?Point = null;
            var next_quad: ?Point = null;
            const reflect = struct {
                fn f(current: Point, control: ?Point) Point {
                    return if (control) |c| current.scale(2).sub(c) else current;
                }
            }.f;
            switch (std.ascii.toUpper(segment.command)) {
                'M' => try self.moveTo(p(base, v[0], v[1])),
                'L' => try self.lineTo(p(base, v[0], v[1])),
                'H' => try self.lineTo(.{ .x = base.x + v[0], .y = self.current.y }),
                'V' => try self.lineTo(.{ .x = self.current.x, .y = base.y + v[0] }),
                'C' => {
                    next_cubic = p(base, v[2], v[3]);
                    try self.cubicTo(p(base, v[0], v[1]), next_cubic.?, p(base, v[4], v[5]));
                },
                'S' => {
                    const c1 = reflect(self.current, cubic_control);
                    next_cubic = p(base, v[0], v[1]);
                    try self.cubicTo(c1, next_cubic.?, p(base, v[2], v[3]));
                },
                'Q' => {
                    next_quad = p(base, v[0], v[1]);
                    try self.quadTo(next_quad.?, p(base, v[2], v[3]));
                },
                'T' => {
                    next_quad = reflect(self.current, quad_control);
                    try self.quadTo(next_quad.?, p(base, v[0], v[1]));
                },
                'A' => try self.arcTo(v[0], v[1], v[2], v[3] != 0, v[4] != 0, p(base, v[5], v[6])),
                'Z' => try self.close(),
                else => unreachable,
            }
            cubic_control = next_cubic;
            quad_control = next_quad;
        }
    }

    pub fn fromText(gpa: Allocator, text: []const u8) Allocator.Error!Outline {
        const data = try Data.parse(gpa, text);
        defer data.deinit(gpa);
        var self: Outline = .init(gpa);
        errdefer self.deinit();
        try self.addData(data);
        return self;
    }

    pub fn transformBy(self: *Outline, m: Matrix) void {
        for (self.points.items) |*p| p.* = m.apply(p.*);
        for (self.marks.items) |*k| k.at = m.apply(k.at);
        self.start = m.apply(self.start);
        self.current = m.apply(self.current);
    }

    /// The smallest box around the drawn shape itself (not its control points). A move alone does not count.
    pub fn bounds(self: Outline) Box {
        var box: Box = .none;
        var i: usize = 0;
        var at: Point = .{ .x = 0, .y = 0 };
        for (self.verbs.items) |verb| switch (verb) {
            .move => {
                at = self.points.items[i];
                i += 1;
            },
            .line => {
                box.add(at);
                at = self.points.items[i];
                box.add(at);
                i += 1;
            },
            .cubic => {
                const c = [4]Point{ at, self.points.items[i], self.points.items[i + 1], self.points.items[i + 2] };
                box.add(c[0]);
                box.add(c[3]);
                var roots: [4]f64 = undefined;
                var n = extrema(c[0].x, c[1].x, c[2].x, c[3].x, roots[0..2]);
                n += extrema(c[0].y, c[1].y, c[2].y, c[3].y, roots[n..][0..2]);
                for (roots[0..n]) |t| box.add(cubicAt(c, t));
                at = c[3];
                i += 3;
            },
            .close => {},
        };
        return box;
    }

    /// Calls `each` with every straight piece of the shape, curves cut until they are within `tolerance` of one.
    /// `closed` is true for the piece a close draws.
    pub fn flatten(self: Outline, tolerance: f64, context: anytype, comptime move: fn (@TypeOf(context), Point) Allocator.Error!void, comptime line: fn (@TypeOf(context), Point) Allocator.Error!void, comptime closed: fn (@TypeOf(context)) Allocator.Error!void) Allocator.Error!void {
        var i: usize = 0;
        var at: Point = .{ .x = 0, .y = 0 };
        for (self.verbs.items) |verb| switch (verb) {
            .move => {
                at = self.points.items[i];
                try move(context, at);
                i += 1;
            },
            .line => {
                at = self.points.items[i];
                try line(context, at);
                i += 1;
            },
            .cubic => {
                const c = [4]Point{ at, self.points.items[i], self.points.items[i + 1], self.points.items[i + 2] };
                const steps = flattenSteps(c, tolerance);
                for (1..steps) |k| try line(context, cubicAt(c, @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(steps))));
                try line(context, c[3]);
                at = c[3];
                i += 3;
            },
            .close => try closed(context),
        };
    }

    /// The length along the shape, what `pathLength` stands for.
    pub fn length(self: Outline, tolerance: f64) f64 {
        const Sum = struct {
            total: f64 = 0,
            at: Point = .{ .x = 0, .y = 0 },
            start: Point = .{ .x = 0, .y = 0 },
            fn move(s: *@This(), p: Point) Allocator.Error!void {
                s.at = p;
                s.start = p;
            }
            fn line(s: *@This(), p: Point) Allocator.Error!void {
                s.total += p.sub(s.at).length();
                s.at = p;
            }
            fn close(s: *@This()) Allocator.Error!void {
                try line(s, s.start);
            }
        };
        var sum: Sum = .{};
        self.flatten(tolerance, &sum, Sum.move, Sum.line, Sum.close) catch unreachable;
        return sum.total;
    }

    /// The vertices with the directions in and out of each, for markers (SVG 1.1 section 11.6.3). The caller frees
    /// the slice. Directions are zero where there is none.
    pub fn vertices(self: Outline, gpa: Allocator) Allocator.Error![]Vertex {
        const out = try gpa.alloc(Vertex, self.marks.items.len);
        const zero: Point = .{ .x = 0, .y = 0 };
        for (out, self.marks.items) |*v, m| v.* = .{ .at = m.at, .in = zero, .out = zero };
        var point: usize = 0;
        var at = zero;
        var start = zero;
        var first_out = zero;
        var mark_index: usize = 0;
        var subpath_mark: usize = 0;
        for (self.verbs.items, 0..) |verb, verb_index| {
            var from_direction = zero;
            var to_direction = zero;
            var end = at;
            switch (verb) {
                .move => {
                    end = self.points.items[point];
                    start = end;
                    first_out = zero;
                    point += 1;
                },
                .line => {
                    end = self.points.items[point];
                    from_direction = end.sub(at);
                    to_direction = from_direction;
                    point += 1;
                },
                .cubic => {
                    const c = self.points.items[point..][0..3];
                    end = c[2];
                    for ([_]Point{ c[0], c[1], c[2] }) |q| if (q.x != at.x or q.y != at.y) {
                        from_direction = q.sub(at);
                        break;
                    };
                    for ([_]Point{ c[1], c[0], at }) |q| if (q.x != end.x or q.y != end.y) {
                        to_direction = end.sub(q);
                        break;
                    };
                    point += 3;
                },
                .close => {
                    end = start;
                    from_direction = end.sub(at);
                    to_direction = from_direction;
                },
            }
            // The direction out of the last vertex passed is the way this piece sets off.
            if (mark_index > 0 and verb != .move and out[mark_index - 1].out.x == 0 and out[mark_index - 1].out.y == 0)
                out[mark_index - 1].out = from_direction;
            if (first_out.x == 0 and first_out.y == 0) first_out = from_direction;
            at = end;
            while (mark_index < out.len and self.marks.items[mark_index].verb_end == verb_index + 1) : (mark_index += 1) {
                out[mark_index].in = to_direction;
                if (verb == .move) subpath_mark = mark_index;
                if (verb == .close) {
                    // A closed subpath joins its end to its beginning.
                    out[mark_index].out = first_out;
                    out[subpath_mark].in = to_direction;
                }
            }
        }
        return out;
    }
};

pub fn cubicAt(c: [4]Point, t: f64) Point {
    const u = 1 - t;
    const a = u * u * u;
    const b = 3 * u * u * t;
    const d = 3 * u * t * t;
    const e = t * t * t;
    return .{ .x = a * c[0].x + b * c[1].x + d * c[2].x + e * c[3].x, .y = a * c[0].y + b * c[1].y + d * c[2].y + e * c[3].y };
}

/// How many straight pieces keep a cubic within `tolerance` (Wang's bound on the second differences).
pub fn flattenSteps(c: [4]Point, tolerance: f64) usize {
    const d1 = c[0].sub(c[1].scale(2)).add(c[2]).length();
    const d2 = c[1].sub(c[2].scale(2)).add(c[3]).length();
    const n = @ceil(@sqrt(3.0 * @max(d1, d2) / (4.0 * @max(tolerance, 1e-6))));
    if (!std.math.isFinite(n)) return 1;
    return @intFromFloat(std.math.clamp(n, 1, 1024));
}

/// The parameters in (0, 1) where one coordinate of a cubic turns.
fn extrema(p0: f64, p1: f64, p2: f64, p3: f64, out: *[2]f64) usize {
    const a = -p0 + 3 * p1 - 3 * p2 + p3;
    const b = 2 * (p0 - 2 * p1 + p2);
    const c = p1 - p0;
    var n: usize = 0;
    const keep = struct {
        fn f(t: f64, o: *[2]f64, k: *usize) void {
            if (t > 0 and t < 1) {
                o[k.*] = t;
                k.* += 1;
            }
        }
    }.f;
    if (@abs(a) < 1e-12) {
        if (@abs(b) > 1e-12) keep(-c / b, out, &n);
    } else {
        const d = b * b - 4 * a * c;
        if (d >= 0) {
            keep((-b + @sqrt(d)) / (2 * a), out, &n);
            keep((-b - @sqrt(d)) / (2 * a), out, &n);
        }
    }
    return n;
}

const testing = std.testing;

fn expectData(text: []const u8, written: []const u8, complete: bool) !void {
    const data = try Data.parse(testing.allocator, text);
    defer data.deinit(testing.allocator);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(written, try std.fmt.bufPrint(&buf, "{f}", .{data}));
    try testing.expectEqual(complete, data.complete);
}

test "commands, repeats and the squeezed forms" {
    try expectData("M10 10 20,20 30 30z", "M10 10 20 20 30 30 z", true);
    try expectData("m1-2.5.5-3e1h4V5", "m1 -2.5 0.5 -30 h4 V5", true);
    try expectData("M0 0a5 5 0 0110 10", "M0 0 a5 5 0 0 1 10 10", true);
    try expectData("M0,0 C1,1 2,2 3,3 4,4 5,5 6,6", "M0 0 C1 1 2 2 3 3 4 4 5 5 6 6", true);
    try expectData("M0 0 L1", "M0 0", false);
    try expectData("L1 1", "", false);
    try expectData("M0 0 X", "M0 0", false);
    try expectData("M0 0,", "M0 0", false);
    try expectData("M 0 0 a 1 1 0 2 0 1 1", "M0 0", false);
    try expectData("none", "", true);
}

test "bounds are of the curve, and arcs end where they say" {
    var curve = try Outline.fromText(testing.allocator, "M0 0 C0 100 100 100 100 0");
    defer curve.deinit();
    const box = curve.bounds();
    try testing.expectApproxEqAbs(@as(f64, 75), box.y1, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 100), box.x1, 1e-9);

    var half = try Outline.fromText(testing.allocator, "M0 0 A50 50 0 0 1 100 0");
    defer half.deinit();
    try testing.expectApproxEqAbs(@as(f64, -50), half.bounds().y0, 0.05);
    try testing.expectEqual(@as(f64, 100), half.current.x);
    try testing.expectApproxEqAbs(std.math.pi * 50.0, half.length(0.001), 0.1);
    // Radii too small are scaled to fit.
    var small = try Outline.fromText(testing.allocator, "M0 0 A1 1 0 0 1 100 0");
    defer small.deinit();
    try testing.expectApproxEqAbs(@as(f64, -50), small.bounds().y0, 0.05);
}

test "drawing after a close starts again where the subpath began" {
    var o = try Outline.fromText(testing.allocator, "M1 1 h2 v2 z l5 0");
    defer o.deinit();
    try testing.expectEqualSlices(Verb, &.{ .move, .line, .line, .close, .move, .line }, o.verbs.items);
    try testing.expectEqual(Point{ .x = 6, .y = 1 }, o.current);
}

test "smooth curves reflect the last control point" {
    var o = try Outline.fromText(testing.allocator, "M0 0 C0 1 1 1 1 0 S2 -1 2 0");
    defer o.deinit();
    try testing.expectEqual(Point{ .x = 1, .y = -1 }, o.points.items[4]);
    var q = try Outline.fromText(testing.allocator, "M0 0 Q1 1 2 0 T4 0");
    defer q.deinit();
    try testing.expectApproxEqAbs(@as(f64, -0.5), q.bounds().y0, 1e-9);
}

test "vertices know the way in and out" {
    var o = try Outline.fromText(testing.allocator, "M0 0 L10 0 L10 10 Z");
    defer o.deinit();
    const v = try o.vertices(testing.allocator);
    defer testing.allocator.free(v);
    try testing.expectEqual(@as(usize, 4), v.len);
    try testing.expectEqual(Point{ .x = 10, .y = 0 }, v[0].out);
    try testing.expectEqual(Point{ .x = 10, .y = 0 }, v[1].in);
    try testing.expectEqual(Point{ .x = 0, .y = 10 }, v[1].out);
    try testing.expectEqual(Point{ .x = -10, .y = -10 }, v[0].in);
    try testing.expectEqual(Point{ .x = 10, .y = 0 }, v[3].out);
}

test "any bytes give a path or a shorter one" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    const alphabet = "MmLlHhVvCcSsQqTtAaZz0123456789 ,.-+e";
    var buf: [60]u8 = undefined;
    for (0..2000) |_| {
        for (&buf) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        buf[0] = 'M';
        var o = try Outline.fromText(testing.allocator, buf[0..r.intRangeAtMost(usize, 1, buf.len)]);
        defer o.deinit();
        _ = o.bounds();
        _ = o.length(1);
        testing.allocator.free(try o.vertices(testing.allocator));
    }
}
