//! Files a person attaches to their chat. Each account's are kept apart, beside its saved chats; a chat refers to them
//! as `ID.ext`, comma-separated. They are not indexed. An administrator may copy one into the library folder.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const max_bytes = 10 * 1024 * 1024;
/// Most files one question takes, and most kept for one account.
pub const max_per_chat = 5;
/// What one account may keep.
pub const Limits = struct { files: u32 = 200, bytes: u64 = 100 * 1024 * 1024 };
/// Most characters of one text file given to the model.
const max_given = 6000;
const piece = 1200;
const id_len = 32;

pub const Kind = enum { txt, md, svg, png, jpg };

pub fn kindOf(name: []const u8) ?Kind {
    const ext = std.fs.path.extension(name);
    if (ext.len < 2) return null;
    if (std.ascii.eqlIgnoreCase(ext, ".jpeg")) return .jpg;
    inline for (@typeInfo(Kind).@"enum".field_names) |f| if (std.ascii.eqlIgnoreCase(ext[1..], f)) return @field(Kind, f);
    return null;
}

pub fn isPicture(kind: Kind) bool {
    return kind == .png or kind == .jpg;
}

/// Whether `ref` is one this module made: nothing else is ever joined to a path.
pub fn validRef(ref: []const u8) bool {
    if (ref.len < id_len + 3 or ref.len > id_len + 4) return false; // ".md" to ".png"
    for (ref[0..id_len]) |c| if (!std.ascii.isHex(c)) return false;
    return ref[id_len] == '.' and kindOf(ref) != null;
}

/// The valid refs of a comma-separated list, at most `max_per_chat`.
pub fn refs(arena: Allocator, list: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |r| if (validRef(r) and out.items.len < max_per_chat) try out.append(arena, r);
    return out.items;
}

/// Whether the bytes are what the name says.
fn fits(kind: Kind, data: []const u8) bool {
    return switch (kind) {
        .png => std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n"),
        .jpg => std.mem.startsWith(u8, data, "\xff\xd8\xff"),
        .txt, .md, .svg => std.unicode.utf8ValidateSlice(data) and std.mem.indexOfScalar(u8, data, 0) == null,
    };
}

/// The name a browser sent, without directories or anything a file name should not hold.
pub fn cleanName(arena: Allocator, sent: []const u8) Allocator.Error![]const u8 {
    const base = if (std.mem.lastIndexOfAny(u8, sent, "/\\")) |i| sent[i + 1 ..] else sent;
    var out: std.ArrayList(u8) = .empty;
    for (base) |c| if (c >= 0x20 and c != 0x7f) try out.append(arena, c);
    var name = std.mem.trimStart(u8, out.items, ". ");
    if (name.len > 120) name = name[name.len - 120 ..];
    while (name.len > 0 and (name[0] & 0xC0) == 0x80) name = name[1..];
    return if (std.unicode.utf8ValidateSlice(name) and name.len > 0) name else "file";
}

pub const Error = error{ Unsupported, TooLarge, TooMany, Full, Io, OutOfMemory };

/// Keeps `data` under `dir` and returns its ref.
pub fn add(io: Io, arena: Allocator, dir: []const u8, sent_name: []const u8, data: []const u8, limits: Limits) Error![]const u8 {
    const name = try cleanName(arena, sent_name);
    const kind = kindOf(name) orelse return error.Unsupported;
    if (data.len > max_bytes) return error.TooLarge;
    if (data.len == 0 or !fits(kind, data)) return error.Unsupported;
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return error.Io;
    var opened = cwd.openDir(io, dir, .{ .iterate = true }) catch return error.Io;
    defer opened.close(io);
    var held: usize = 0;
    var bytes: u64 = 0;
    var it = opened.iterate();
    while (it.next(io) catch return error.Io) |e| {
        if (!validRef(e.name)) continue;
        held += 1;
        bytes += (opened.statFile(io, e.name, .{}) catch return error.Io).size;
    }
    if (held >= limits.files) return error.TooMany;
    if (bytes + data.len > limits.bytes) return error.Full;
    var random: [id_len / 2]u8 = undefined;
    io.random(&random);
    const ref = try std.fmt.allocPrint(arena, "{s}.{t}", .{ std.fmt.bytesToHex(random, .lower), kind });
    opened.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.name", .{ref}), .data = name }) catch return error.Io;
    opened.writeFile(io, .{ .sub_path = ref, .data = data }) catch return error.Io;
    return ref;
}

pub const File = struct { name: []const u8, kind: Kind, data: []const u8 };

/// Null when there is no such file here.
pub fn load(io: Io, arena: Allocator, dir: []const u8, ref: []const u8) Allocator.Error!?File {
    if (!validRef(ref)) return null;
    const cwd = Io.Dir.cwd();
    const path = try std.fs.path.join(arena, &.{ dir, ref });
    const data = cwd.readFileAlloc(io, path, arena, .limited(max_bytes + 1)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const name = cwd.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.name", .{path}), arena, .limited(512)) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else ref;
    return .{ .name = name, .kind = kindOf(ref).?, .data = data };
}

pub fn remove(io: Io, arena: Allocator, dir: []const u8, ref: []const u8) Allocator.Error!void {
    if (!validRef(ref)) return;
    const cwd = Io.Dir.cwd();
    const path = try std.fs.path.join(arena, &.{ dir, ref });
    cwd.deleteFile(io, path) catch {};
    cwd.deleteFile(io, try std.fmt.allocPrint(arena, "{s}.name", .{path})) catch {};
}

/// Copies the file into `folder` under its own name; a file already there is left, and this one numbered.
pub fn keep(io: Io, arena: Allocator, folder: []const u8, file: File) Error![]const u8 {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, folder) catch return error.Io;
    const ext = std.fs.path.extension(file.name);
    const stem = file.name[0 .. file.name.len - ext.len];
    var n: u32 = 1;
    while (n < 100) : (n += 1) {
        const name = if (n == 1) file.name else try std.fmt.allocPrint(arena, "{s} ({d}){s}", .{ stem, n, ext });
        const path = try std.fs.path.join(arena, &.{ folder, name });
        var made = cwd.createFile(io, path, .{ .exclusive = true }) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return error.Io,
        };
        defer made.close(io);
        made.writeStreamingAll(io, file.data) catch return error.Io;
        return name;
    }
    return error.TooMany;
}

/// What of a long text to give the model: the pieces that share the most words with the question, in their order.
pub fn excerpt(arena: Allocator, text: []const u8, question: []const u8) Allocator.Error![]const u8 {
    if (text.len <= max_given) return text;
    const Piece = struct { at: usize, text: []const u8, score: usize };
    var pieces: std.ArrayList(Piece) = .empty;
    var from: usize = 0;
    while (from < text.len) {
        var end = @min(from + piece, text.len);
        if (end < text.len) end = if (std.mem.lastIndexOfAny(u8, text[from..end], " \n")) |i| from + i + 1 else end;
        while (end < text.len and (text[end] & 0xC0) == 0x80) end += 1;
        var score: usize = 0;
        var words = std.mem.tokenizeAny(u8, question, " \r\n\t.,;:!?()\"'");
        while (words.next()) |w| if (w.len > 3 and std.ascii.findIgnoreCase(text[from..end], w) != null) {
            score += 1;
        };
        try pieces.append(arena, .{ .at = from, .text = text[from..end], .score = score });
        from = end;
    }
    std.mem.sort(Piece, pieces.items, {}, struct {
        fn best(_: void, a: Piece, b: Piece) bool {
            return a.score > b.score or (a.score == b.score and a.at < b.at);
        }
    }.best);
    const taken = pieces.items[0..@min(pieces.items.len, max_given / piece)];
    std.mem.sort(Piece, taken, {}, struct {
        fn order(_: void, a: Piece, b: Piece) bool {
            return a.at < b.at;
        }
    }.order);
    var out: std.ArrayList(u8) = .empty;
    for (taken) |p| {
        if (out.items.len > 0) try out.appendSlice(arena, "\n[…]\n");
        try out.appendSlice(arena, p.text);
    }
    return out.items;
}

test "a file is kept only when it is what its name says, and copied without overwriting" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/files", .{tmp.sub_path});
    try testing.expectError(error.Unsupported, add(testing.io, a, dir, "x.exe", "MZ", .{}));
    try testing.expectError(error.Unsupported, add(testing.io, a, dir, "x.png", "not a picture", .{}));
    const ref = try add(testing.io, a, dir, "../../My notes.MD", "# Notes", .{});
    try testing.expectError(error.TooMany, add(testing.io, a, dir, "b.txt", "x", .{ .files = 1 }));
    try testing.expectError(error.Full, add(testing.io, a, dir, "b.txt", "x", .{ .bytes = 7 }));
    try testing.expect(validRef(ref));
    try testing.expect(!validRef("../../etc/passwd"));
    const got = (try load(testing.io, a, dir, ref)).?;
    try testing.expectEqualStrings("My notes.MD", got.name);
    const folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/library", .{tmp.sub_path});
    try testing.expectEqualStrings("My notes.MD", try keep(testing.io, a, folder, got));
    try testing.expectEqualStrings("My notes (2).MD", try keep(testing.io, a, folder, got));
    try remove(testing.io, a, dir, ref);
    try testing.expect(try load(testing.io, a, dir, ref) == null);
}

test "a long text gives the pieces the question is about" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var long: std.ArrayList(u8) = .empty;
    for (0..800) |_| try long.appendSlice(a, "filler words here. ");
    try long.appendSlice(a, "The quickening doctrine matters. ");
    for (0..800) |_| try long.appendSlice(a, "other filler text. ");
    const text = long.items;
    const got = try excerpt(a, text, "what is the quickening doctrine");
    try testing.expect(got.len < 7000);
    try testing.expect(std.mem.indexOf(u8, got, "quickening doctrine") != null);
}
