// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `svgtool`: a command line over the library.

const std = @import("std");
const Io = std.Io;
const svg = @import("svg");

const usage =
    \\usage: svgtool COMMAND ...
    \\  roundtrip FILE...   read each file, write it, and check that reading that gives the same
    \\  format IN OUT       read IN and write it to OUT (.svgz is compressed)
    \\  render IN OUT.png [-w PIXELS] [-h PIXELS] [-s SCALE] [-b COLOUR]
    \\         [-a NAME=FAMILY]... [-R ROOT]
    \\                      draw IN; pictures it names beside it (or under ROOT) are read
    \\  clean IN OUT [--keep-foreign] [--keep-links]
    \\                      remove scripts and outside references from a file that is not trusted
    \\  compare A.png B.png  the percentage of pixels that clearly differ
    \\
;

pub fn main(init: std.process.Init) u8 {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const command = args.next() orelse return fail(init.io, usage, .{});
    if (std.mem.eql(u8, command, "roundtrip")) return roundtrip(init.io, init.gpa, &args);
    if (std.mem.eql(u8, command, "format")) {
        const in = args.next() orelse return fail(init.io, usage, .{});
        const out = args.next() orelse return fail(init.io, usage, .{});
        format(init.io, init.gpa, in, out) catch |e| return fail(init.io, "{s}: {t}\n", .{ in, e });
        return 0;
    }
    if (std.mem.eql(u8, command, "clean")) {
        const in = args.next() orelse return fail(init.io, usage, .{});
        const out = args.next() orelse return fail(init.io, usage, .{});
        var options: svg.sanitize.Options = .{};
        while (args.next()) |flag| {
            if (std.mem.eql(u8, flag, "--keep-foreign")) {
                options.keep_foreign = true;
            } else if (std.mem.eql(u8, flag, "--keep-links")) {
                options.keep_links = true;
            } else return fail(init.io, usage, .{});
        }
        clean(init.io, init.gpa, in, out, options) catch |e| return fail(init.io, "{s}: {t}\n", .{ in, e });
        return 0;
    }
    if (std.mem.eql(u8, command, "render")) {
        const in = args.next() orelse return fail(init.io, usage, .{});
        const out = args.next() orelse return fail(init.io, usage, .{});
        var options: svg.renderer.Options = .{};
        var aliases: [16][]const u8 = undefined;
        var alias_count: usize = 0;
        var root: ?[]const u8 = null;
        while (args.next()) |flag| {
            const value = args.next() orelse return fail(init.io, usage, .{});
            if (std.mem.eql(u8, flag, "-w")) {
                options.width = std.fmt.parseInt(u32, value, 10) catch return fail(init.io, usage, .{});
            } else if (std.mem.eql(u8, flag, "-h")) {
                options.height = std.fmt.parseInt(u32, value, 10) catch return fail(init.io, usage, .{});
            } else if (std.mem.eql(u8, flag, "-s")) {
                options.scale = std.fmt.parseFloat(f64, value) catch return fail(init.io, usage, .{});
            } else if (std.mem.eql(u8, flag, "-b")) {
                options.background = svg.Color.parse(value) orelse return fail(init.io, usage, .{});
            } else if (std.mem.eql(u8, flag, "-R")) {
                root = value;
            } else if (std.mem.eql(u8, flag, "-a") and alias_count < aliases.len) {
                aliases[alias_count] = value;
                alias_count += 1;
            } else return fail(init.io, usage, .{});
        }
        draw(init.io, init.gpa, in, out, options, aliases[0..alias_count], root) catch |e| return fail(init.io, "{s}: {t}\n", .{ in, e });
        return 0;
    }
    if (std.mem.eql(u8, command, "compare")) {
        const a = args.next() orelse return fail(init.io, usage, .{});
        const b = args.next() orelse return fail(init.io, usage, .{});
        const share = compare(init.io, init.gpa, a, b) catch |e| return fail(init.io, "{s}: {t}\n", .{ a, e });
        var buf: [64]u8 = undefined;
        var w = Io.File.stdout().writerStreaming(init.io, &buf);
        w.interface.print("{d:.2}\n", .{share}) catch {};
        w.interface.flush() catch {};
        return 0;
    }
    return fail(init.io, usage, .{});
}

/// The percentage of pixels that differ by more than a little, both pictures laid on white. Differences in how
/// edges are smoothed stay under the threshold more often than not.
fn compare(io: Io, gpa: std.mem.Allocator, a: []const u8, b: []const u8) !f64 {
    var images: [2]svg.png.Image = undefined;
    var n: usize = 0;
    defer for (images[0..n]) |im| im.deinit(gpa);
    for ([_][]const u8{ a, b }) |path| {
        const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
        defer gpa.free(bytes);
        images[n] = try svg.png.decode(gpa, bytes, 64 << 20);
        n += 1;
    }
    if (images[0].width != images[1].width or images[0].height != images[1].height) return error.SizesDiffer;
    var different: usize = 0;
    const pixels = images[0].pixels.len / 4;
    for (0..pixels) |i| {
        const p = images[0].pixels[i * 4 ..][0..4];
        const q = images[1].pixels[i * 4 ..][0..4];
        for (0..3) |k| {
            const x = svg.surface.mul255(p[k], p[3]) + 255 - p[3];
            const y = svg.surface.mul255(q[k], q[3]) + 255 - q[3];
            if (@max(x, y) - @min(x, y) > 40) {
                different += 1;
                break;
            }
        }
    }
    return @as(f64, @floatFromInt(different)) * 100 / @as(f64, @floatFromInt(pixels));
}

/// Reads pictures named by a relative path, inside the folder of the drawing only.
const Beside = struct {
    io: Io,
    dir: Io.Dir,
    /// How many folders up from `dir` a path may climb and still be inside the root.
    above: usize,

    fn fetch(context: ?*anyopaque, gpa: std.mem.Allocator, href: []const u8) std.mem.Allocator.Error!?[]u8 {
        const self: *Beside = @ptrCast(@alignCast(context.?));
        if (href.len == 0 or std.mem.indexOfScalar(u8, href, ':') != null or std.fs.path.isAbsolute(href)) return null;
        var parts = std.mem.splitAny(u8, href, "/\\");
        var up: usize = 0;
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) {
            up += 1;
        };
        if (up > self.above) return null;
        return self.dir.readFileAlloc(self.io, href, gpa, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }
};

fn draw(io: Io, gpa: std.mem.Allocator, in: []const u8, out: []const u8, options: svg.renderer.Options, aliases: []const []const u8, root: ?[]const u8) !void {
    const doc = try load(io, gpa, in);
    defer doc.destroy();
    const folder_of_input = std.fs.path.dirname(in) orelse ".";
    var above: usize = 0;
    if (root) |r| {
        const inside = try std.fs.path.relative(gpa, ".", null, r, folder_of_input);
        defer gpa.free(inside);
        if (std.mem.startsWith(u8, inside, "..")) return error.NotUnderRoot;
        var parts = std.mem.tokenizeScalar(u8, inside, '/');
        while (parts.next()) |_| above += 1;
    }
    var dir = try Io.Dir.cwd().openDir(io, folder_of_input, .{});
    defer dir.close(io);
    var beside: Beside = .{ .io = io, .dir = dir, .above = above };
    var fonts: svg.FontSet = .init(gpa, io);
    defer fonts.deinit();
    for ([_][]const u8{ "/usr/share/fonts", "/usr/local/share/fonts" }) |folder| try fonts.addFolder(folder);
    for (aliases) |a| {
        const eq = std.mem.indexOfScalar(u8, a, '=') orelse return error.BadAlias;
        try fonts.alias(a[0..eq], a[eq + 1 ..]);
    }
    var with = options;
    with.fonts = &fonts;
    with.resolver = .{ .context = &beside, .fetch = Beside.fetch };
    const picture = try svg.render(gpa, doc, with);
    defer picture.deinit(gpa);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try picture.writePng(gpa, &aw.writer);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = aw.written() });
}

fn fail(io: Io, comptime text: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print(text, args) catch {};
    w.interface.flush() catch {};
    return 2;
}

fn load(io: Io, gpa: std.mem.Allocator, path: []const u8) !*svg.Document {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024 * 1024));
    defer gpa.free(bytes);
    return svg.Document.parse(gpa, bytes, .{}, null);
}

fn format(io: Io, gpa: std.mem.Allocator, in: []const u8, out: []const u8) !void {
    const doc = try load(io, gpa, in);
    defer doc.destroy();
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try doc.write(gpa, &aw.writer, .{ .gzip = std.ascii.endsWithIgnoreCase(out, ".svgz") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = aw.written() });
}

fn clean(io: Io, gpa: std.mem.Allocator, in: []const u8, out: []const u8, options: svg.sanitize.Options) !void {
    const doc = try load(io, gpa, in);
    defer doc.destroy();
    const report = try svg.sanitize.sanitize(gpa, doc, options);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try doc.write(gpa, &aw.writer, .{ .gzip = std.ascii.endsWithIgnoreCase(out, ".svgz") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = aw.written() });
    _ = fail(io, "removed {d} elements and {d} attributes\n", .{ report.elements, report.attributes });
}

fn roundtrip(io: Io, gpa: std.mem.Allocator, args: anytype) u8 {
    var good: usize = 0;
    var bad: usize = 0;
    while (args.next()) |path| {
        check(io, gpa, path) catch |e| {
            _ = fail(io, "{s}: {t}\n", .{ path, e });
            bad += 1;
            continue;
        };
        good += 1;
    }
    _ = fail(io, "{d} read and written the same, {d} failed\n", .{ good, bad });
    return if (bad == 0) 0 else 1;
}

fn check(io: Io, gpa: std.mem.Allocator, path: []const u8) !void {
    const first = try load(io, gpa, path);
    defer first.destroy();
    const once = try first.toString(gpa);
    defer gpa.free(once);
    const second = try svg.Document.parse(gpa, once, .{}, null);
    defer second.destroy();
    const twice = try second.toString(gpa);
    defer gpa.free(twice);
    if (!std.mem.eql(u8, once, twice)) return error.Differs;
}
