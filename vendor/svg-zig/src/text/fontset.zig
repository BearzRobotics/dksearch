// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The fonts there are to draw with: those of the folders the caller names, found by family, weight and slant, and
//! read when first used.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Font = @import("font.zig").Font;
const Bytes = @import("font.zig").Bytes;

pub const Face = struct {
    path: []const u8,
    index: u32,
    family: []const u8,
    weight: u16,
    italic: bool,
    monospace: bool,
    state: enum { unread, ready, bad } = .unread,
    font: Font = undefined,
};

/// What the CSS generic families and the usual names of absent fonts stand for, best first.
const substitutes = [_]struct { []const u8, []const []const u8 }{
    .{ "serif", &.{ "DejaVu Serif", "Liberation Serif", "Noto Serif", "FreeSerif", "Times New Roman" } },
    .{ "sans-serif", &.{ "DejaVu Sans", "Liberation Sans", "Noto Sans", "FreeSans", "Arial" } },
    // The names fontconfig gives the generic families, which Inkscape writes into files.
    .{ "sans", &.{ "DejaVu Sans", "Liberation Sans", "Noto Sans", "FreeSans" } },
    .{ "bitstream vera sans", &.{"DejaVu Sans"} },
    .{ "bitstream vera serif", &.{"DejaVu Serif"} },
    .{ "bitstream vera sans mono", &.{"DejaVu Sans Mono"} },
    .{ "monospace", &.{ "DejaVu Sans Mono", "Liberation Mono", "Noto Sans Mono", "FreeMono", "Courier New" } },
    .{ "cursive", &.{ "Z003", "URW Chancery L", "DejaVu Serif" } },
    .{ "fantasy", &.{ "DejaVu Sans", "Liberation Sans" } },
    .{ "system-ui", &.{ "Cantarell", "Ubuntu", "DejaVu Sans", "Noto Sans" } },
    .{ "arial", &.{ "Liberation Sans", "Arimo", "Nimbus Sans", "FreeSans" } },
    .{ "helvetica", &.{ "Nimbus Sans", "TeX Gyre Heros", "Liberation Sans", "FreeSans" } },
    .{ "times", &.{ "Liberation Serif", "Nimbus Roman", "FreeSerif" } },
    .{ "times new roman", &.{ "Liberation Serif", "Tinos", "Nimbus Roman", "FreeSerif" } },
    .{ "courier", &.{ "Liberation Mono", "Nimbus Mono PS", "FreeMono" } },
    .{ "courier new", &.{ "Liberation Mono", "Cousine", "FreeMono" } },
    .{ "verdana", &.{ "DejaVu Sans", "Liberation Sans" } },
    .{ "georgia", &.{ "Gelasio", "DejaVu Serif" } },
};

pub const FontSet = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    faces: std.ArrayList(Face) = .empty,
    aliases: std.ArrayList(Alias) = .empty,
    /// Characters no preferred face had, and the face found for them.
    fallbacks: std.AutoHashMapUnmanaged(u21, ?u32) = .empty,

    pub const max_file = 64 * 1024 * 1024;

    pub const Alias = struct { name: []const u8, family: []const u8 };

    /// Makes `name` in a document mean the installed `family`.
    pub fn alias(self: *FontSet, name: []const u8, family: []const u8) Allocator.Error!void {
        const a = self.arena.allocator();
        try self.aliases.append(a, .{ .name = try a.dupe(u8, name), .family = try a.dupe(u8, family) });
    }

    pub fn init(gpa: Allocator, io: Io) FontSet {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *FontSet) void {
        self.faces.deinit(self.gpa);
        self.fallbacks.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Adds every `.ttf`, `.otf` and `.ttc` under `path`. A folder that is not there, and a file that cannot be
    /// read, are passed over.
    pub fn addFolder(self: *FontSet, path: []const u8) Allocator.Error!void {
        var dir = Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var walker = try dir.walk(self.gpa);
        defer walker.deinit();
        while (walker.next(self.io) catch return) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            const ext = std.fs.path.extension(entry.basename);
            const eq = std.ascii.eqlIgnoreCase;
            if (!eq(ext, ".ttf") and !eq(ext, ".otf") and !eq(ext, ".ttc")) continue;
            const full = try std.fs.path.join(self.arena.allocator(), &.{ path, entry.path });
            self.describe(full) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
    }

    /// Reads only the tables that say what a file holds, which is far quicker than reading a thousand whole fonts.
    fn describe(self: *FontSet, path: []const u8) !void {
        var file = try Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        var head: [12]u8 = undefined;
        if (try file.readPositionalAll(self.io, &head, 0) != head.len) return;
        var offsets: [64]u32 = undefined;
        var count: u32 = 1;
        offsets[0] = 0;
        if (std.mem.eql(u8, head[0..4], "ttcf")) {
            count = @min(std.mem.readInt(u32, head[8..12], .big), offsets.len);
            var raw: [offsets.len * 4]u8 = undefined;
            if (try file.readPositionalAll(self.io, raw[0 .. count * 4], 12) != count * 4) return;
            for (offsets[0..count], 0..) |*o, i| o.* = std.mem.readInt(u32, raw[i * 4 ..][0..4], .big);
        }
        for (offsets[0..count], 0..) |offset, index| {
            // A small font of just the descriptive tables, for `Font.info` to read.
            var dir: [12 + 64 * 16]u8 = undefined;
            if (try file.readPositionalAll(self.io, dir[0..12], offset) != 12) continue;
            const n: usize = @min(std.mem.readInt(u16, dir[4..6], .big), 64);
            if (try file.readPositionalAll(self.io, dir[12..][0 .. n * 16], offset + 12) != n * 16) continue;
            var small: std.ArrayList(u8) = .empty;
            defer small.deinit(self.gpa);
            try small.appendSlice(self.gpa, dir[0 .. 12 + n * 16]);
            std.mem.writeInt(u16, small.items[4..6], @intCast(n), .big);
            for (0..n) |i| {
                const entry = 12 + i * 16;
                const tag = dir[entry..][0..4];
                const wanted = std.mem.eql(u8, tag, "name") or std.mem.eql(u8, tag, "OS/2") or std.mem.eql(u8, tag, "post") or std.mem.eql(u8, tag, "head");
                const at = std.mem.readInt(u32, dir[entry + 8 ..][0..4], .big);
                const len = std.mem.readInt(u32, dir[entry + 12 ..][0..4], .big);
                var new_len: u32 = 0;
                const new_at: u32 = @intCast(small.items.len);
                if (wanted and len <= 1 << 20) {
                    const space = try small.addManyAsSlice(self.gpa, len);
                    new_len = @intCast(try file.readPositionalAll(self.io, space, at));
                }
                std.mem.writeInt(u32, small.items[entry + 8 ..][0..4], new_at, .big);
                std.mem.writeInt(u32, small.items[entry + 12 ..][0..4], new_len, .big);
            }
            const info = (try Font.info(self.arena.allocator(), small.items, 0)) orelse continue;
            try self.faces.append(self.gpa, .{
                .path = path,
                .index = @intCast(index),
                .family = info.family,
                .weight = info.weight,
                .italic = info.italic,
                .monospace = info.monospace,
            });
        }
    }

    /// The parsed font of a face, read on first use.
    pub fn load(self: *FontSet, i: u32) Allocator.Error!?*const Font {
        const face = &self.faces.items[i];
        if (face.state == .unread) {
            face.state = .bad;
            const data = Io.Dir.cwd().readFileAlloc(self.io, face.path, self.arena.allocator(), .limited(max_file)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            face.font = Font.parse(data, face.index) catch return null;
            face.state = .ready;
        }
        return if (face.state == .ready) &face.font else null;
    }

    /// How far a face is from what is asked (CSS Fonts 4 section 5.2, simplified): slant first, then weight.
    fn distance(face: Face, weight: u16, italic: bool) u32 {
        const w: i32 = face.weight;
        const want: i32 = weight;
        var d: u32 = @intCast(@abs(w - want));
        // Lighter requests prefer lighter faces and bold ones bolder.
        if ((want < 400 and w > want) or (want > 500 and w < want)) d += 1000;
        if (face.italic != italic) d += 100000;
        return d;
    }

    pub fn inFamily(self: *FontSet, family: []const u8, weight: u16, italic: bool) ?u32 {
        var best: ?u32 = null;
        var best_distance: u32 = std.math.maxInt(u32);
        for (self.faces.items, 0..) |f, i| {
            if (!std.ascii.eqlIgnoreCase(f.family, family) or f.state == .bad) continue;
            var d = distance(f, weight, italic) * 2;
            // Between equals, the plainer file name: not a condensed or display cut.
            if (std.mem.indexOf(u8, f.path, "Condensed") != null or std.mem.indexOf(u8, f.path, "ExtraLight") != null) d += 1;
            if (d < best_distance) {
                best_distance = d;
                best = @intCast(i);
            }
        }
        return best;
    }

    /// The faces to try, in order, for a CSS `font-family` list.
    pub fn match(self: *FontSet, gpa: Allocator, families: []const u8, weight: u16, italic: bool, out: *std.ArrayList(u32)) Allocator.Error!void {
        var it = std.mem.splitScalar(u8, families, ',');
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t\r\n\"'");
            if (name.len > 0) try self.matchName(gpa, name, weight, italic, out);
        }
        try self.lastResort(gpa, weight, italic, out);
    }

    /// The faces one family name stands for.
    pub fn matchName(self: *FontSet, gpa: Allocator, name: []const u8, weight: u16, italic: bool, out: *std.ArrayList(u32)) Allocator.Error!void {
        for (self.aliases.items) |a| if (std.ascii.eqlIgnoreCase(a.name, name)) {
            if (self.inFamily(a.family, weight, italic)) |i| try out.append(gpa, i);
        };
        if (self.inFamily(name, weight, italic)) |i| return out.append(gpa, i);
        for (substitutes) |s| {
            if (!std.ascii.eqlIgnoreCase(s[0], name)) continue;
            for (s[1]) |other| if (self.inFamily(other, weight, italic)) |i| {
                try out.append(gpa, i);
                break;
            };
        }
    }

    /// Whatever was asked, something to fall back on.
    pub fn lastResort(self: *FontSet, gpa: Allocator, weight: u16, italic: bool, out: *std.ArrayList(u32)) Allocator.Error!void {
        for ([_][]const u8{ "serif", "sans-serif" }) |generic| try self.matchName(gpa, generic, weight, italic, out);
        if (out.items.len == 0 and self.faces.items.len > 0) try out.append(gpa, 0);
    }

    /// Any face with the character, for what none of the asked-for faces has. Faces are tried in name order so the
    /// answer does not depend on the order folders were listed in; the search is remembered.
    pub fn fallback(self: *FontSet, c: u21) Allocator.Error!?u32 {
        if (self.fallbacks.get(c)) |f| return f;
        var found: ?u32 = null;
        var tried: u32 = 0;
        const preferred = [_][]const u8{ "DejaVu Sans", "FreeSerif", "Noto Sans", "SBL Hebrew", "Ezra SIL", "Noto Serif Hebrew", "Noto Sans Arabic", "Noto Sans CJK SC", "Noto Sans Symbols", "Noto Music" };
        for (preferred) |name| {
            const i = self.inFamily(name, 400, false) orelse continue;
            const font = (try self.load(i)) orelse continue;
            if (font.glyph(c) != 0) {
                found = i;
                break;
            }
        }
        if (found == null) for (self.faces.items, 0..) |f, i| {
            if (f.weight != 400 or f.italic) continue;
            if (tried == 200) break;
            tried += 1;
            const font = (try self.load(@intCast(i))) orelse continue;
            if (font.glyph(c) != 0) {
                found = @intCast(i);
                break;
            }
        };
        try self.fallbacks.put(self.gpa, c, found);
        return found;
    }
};
