//! The server's own look (`[branding]`): its name, logo, favicon, footer line, theme and extra style rules. Read once
//! when the server starts and then only read, so every page and every thread may look at `current`.

const std = @import("std");
const dk = @import("dksearch");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const max_file_bytes = 1024 * 1024;

pub const Asset = struct { bytes: []const u8, content_type: []const u8 };

pub const Brand = struct {
    name: []const u8 = "dksearch",
    footer: []const u8 = "",
    logo: ?Asset = null,
    favicon: ?Asset = null,
    /// Rules served as `/assets/brand.css`, after the built-in stylesheet: empty when nothing is changed.
    css: []const u8 = "",
};

pub var current: Brand = .{};

const light = ":root{--bg:#ffffff;--fg:#1b1f23;--muted:#5a6370;--accent:#1a5fb4;--visited:#7b3fa8;--border:#d5d9de;--mark:#fff1a8;" ++
    "--page:#f3f5f8;--card:#ffffff;--card-2:#f6f8fa;--ok:#1a7f37;--warn:#9a6700;--err:#c01c28;--run:#1a5fb4;--ok-bg:#e6f4ea;--warn-bg:#fdf3d6;--err-bg:#fbe7e9;--run-bg:#e5eefb;color-scheme:light}\n";
const dark = ":root{--bg:#15181c;--fg:#e6e8eb;--muted:#9aa4b1;--accent:#78aeed;--visited:#c09be0;--border:#2c323a;--mark:#5a4a00;" ++
    "--page:#0e1115;--card:#171b21;--card-2:#1d2229;--ok:#56d364;--warn:#e3b341;--err:#ff7b72;--run:#78aeed;--ok-bg:#12301b;--warn-bg:#33270a;--err-bg:#3a1618;--run-bg:#12263f;color-scheme:dark}\n";
const sepia = ":root{--bg:#f7f0e1;--fg:#3a3026;--muted:#73644f;--accent:#8a4b14;--visited:#6d3f66;--border:#d8c9a8;--mark:#f2d98a;" ++
    "--page:#efe6d2;--card:#f7f0e1;--card-2:#f1e8d4;--ok:#47702b;--warn:#8a5a00;--err:#a33020;--run:#8a4b14;--ok-bg:#e3ead0;--warn-bg:#f3e2b4;--err-bg:#f2d8cc;--run-bg:#eadfc4;color-scheme:light}\n";
const contrast = ":root{--bg:#000000;--fg:#ffffff;--muted:#d0d0d0;--accent:#ffd400;--visited:#ff9ef0;--border:#ffffff;--mark:#004f9e;" ++
    "--page:#000000;--card:#000000;--card-2:#141414;--ok:#4cff6a;--warn:#ffd400;--err:#ff8080;--run:#66ccff;--ok-bg:#00280a;--warn-bg:#2e2600;--err-bg:#330000;--run-bg:#00223a;color-scheme:dark}\n";

/// The rules for a theme, the colours that replace its own, and the owner's extra rules.
pub fn styleFor(arena: Allocator, b: dk.config.Branding, extra: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, switch (b.theme) {
        .auto => "",
        .light => light,
        .dark => dark,
        .sepia => sepia,
        .contrast => contrast,
    });
    for ([_][2][]const u8{ .{ "--accent", b.accent }, .{ "--bg", b.background }, .{ "--fg", b.text } }) |pair| {
        if (pair[1].len == 0) continue;
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, ":root{{{s}:{s}}}\n", .{ pair[0], pair[1] }));
    }
    try out.appendSlice(arena, extra);
    return out.items;
}

fn contentType(path: []const u8) ?[]const u8 {
    const kinds = [_][2][]const u8{ .{ ".png", "image/png" }, .{ ".svg", "image/svg+xml" }, .{ ".ico", "image/x-icon" }, .{ ".jpg", "image/jpeg" }, .{ ".jpeg", "image/jpeg" }, .{ ".gif", "image/gif" }, .{ ".webp", "image/webp" } };
    for (kinds) |k| if (std.ascii.endsWithIgnoreCase(path, k[0])) return k[1];
    return null;
}

pub const LoadError = error{ OutOfMemory, BadBrandingFile };

/// Reads the files `b` names. `bad` is the one that could not be used.
pub fn load(io: Io, arena: Allocator, b: dk.config.Branding, bad: *[]const u8) LoadError!Brand {
    const extra: []const u8 = if (b.css_file.len == 0) "" else try read(io, arena, b.css_file, bad);
    var out: Brand = .{ .footer = b.footer, .css = try styleFor(arena, b, extra) };
    if (b.name.len > 0) out.name = b.name;
    for ([_]struct { path: []const u8, into: *?Asset }{ .{ .path = b.logo, .into = &out.logo }, .{ .path = b.favicon, .into = &out.favicon } }) |f| {
        if (f.path.len == 0) continue;
        const kind = contentType(f.path) orelse {
            bad.* = f.path;
            return error.BadBrandingFile;
        };
        f.into.* = .{ .bytes = try read(io, arena, f.path, bad), .content_type = kind };
    }
    return out;
}

fn read(io: Io, arena: Allocator, path: []const u8, bad: *[]const u8) LoadError![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        bad.* = path;
        return error.BadBrandingFile;
    };
}

const testing = std.testing;

test "a theme and colours become rules; a file that is no picture is refused" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("", try styleFor(a, .{}, ""));
    const css = try styleFor(a, .{ .theme = .sepia, .accent = "#336699" }, ".x{}");
    try testing.expect(std.mem.indexOf(u8, css, "--bg:#f7f0e1") != null);
    try testing.expect(std.mem.indexOf(u8, css, ":root{--accent:#336699}\n.x{}") != null);
    var bad: []const u8 = "";
    try testing.expectError(error.BadBrandingFile, load(testing.io, a, .{ .logo = "logo.exe" }, &bad));
    try testing.expectEqualStrings("logo.exe", bad);
}
