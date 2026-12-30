//! SVG pictures drawn to pixels by svg-zig, for thumbnails and search by image (docs/decisions/0134).
//!
//! The file is one nobody here wrote. Nothing in it is run and nothing outside it is read (no resolver is given, so
//! pictures and fonts it names elsewhere are left out); its size, the picture drawn and the number of things in it
//! are bounded. Text is drawn with the fonts installed on this machine.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const svg = @import("svg");

/// Files larger than this are not drawn. Posters with pictures inside them run to tens of megabytes.
pub const max_bytes: usize = 128 * 1024 * 1024;
const max_elements = 200_000;

pub const Error = error{ NotADrawing, TooLarge, OutOfMemory };

/// Whether `data` is worth trying as SVG: an XML or `<svg` beginning. The reader decides.
pub fn looksLikeSvg(data: []const u8) bool {
    var head = data[0..@min(data.len, 512)];
    if (std.mem.startsWith(u8, head, "\xef\xbb\xbf")) head = head[3..];
    head = std.mem.trimStart(u8, head, " \t\r\n");
    return std.mem.startsWith(u8, head, "<svg") or std.mem.startsWith(u8, head, "<?xml") or std.mem.startsWith(u8, head, "<!--") or std.mem.startsWith(u8, head, "<!DOCTYPE svg");
}

pub const Picture = struct {
    /// `width * height` pixels of 3 bytes (red, green, blue), row by row, on white.
    pixels: []u8,
    width: u32,
    height: u32,
    /// The size the file itself asks for, in CSS pixels.
    natural_width: u32,
    natural_height: u32,

    pub fn deinit(self: Picture, gpa: Allocator) void {
        gpa.free(self.pixels);
    }
};

/// What draws: the installed fonts, found once, on the first drawing. One drawing is made at a
/// time, since the fonts are read as they are first used.
pub const Artist = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    fonts: ?svg.FontSet = null,
    /// Where to look for fonts; a folder that is not there is passed over.
    folders: []const []const u8 = &.{ "/usr/share/fonts", "/usr/local/share/fonts" },

    pub fn init(gpa: Allocator, io: Io) Artist {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Artist) void {
        if (self.fonts) |*f| f.deinit();
    }

    /// `data` drawn so that its longer side is `side` pixels. The caller calls `deinit` on the picture with `gpa`.
    pub fn draw(self: *Artist, gpa: Allocator, data: []const u8, side: u32) Error!Picture {
        if (data.len > max_bytes) return error.TooLarge;
        const document = svg.Document.parse(gpa, data, .{}, null) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.NotADrawing,
        };
        defer document.destroy();
        if (document.root.tag() != .svg) return error.NotADrawing;
        const natural = svg.renderer.intrinsicSize(document.root, .{});

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.fonts == null) {
            var set: svg.FontSet = .init(self.gpa, self.io);
            errdefer set.deinit();
            for (self.folders) |folder| try set.addFolder(folder);
            self.fonts = set;
        }
        var options: svg.renderer.Options = .{
            .background = .{ .r = 255, .g = 255, .b = 255 },
            .max_elements = max_elements,
            .fonts = &self.fonts.?,
        };
        if (natural.width >= natural.height) options.width = side else options.height = side;
        const picture = svg.render(gpa, document, options) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            error.NotSvg => error.NotADrawing,
        };
        defer picture.deinit(gpa);
        const rgb = try gpa.alloc(u8, @as(usize, picture.width) * picture.height * 3);
        for (0..@as(usize, picture.width) * picture.height) |i| @memcpy(rgb[i * 3 ..][0..3], picture.pixels[i * 4 ..][0..3]);
        return .{
            .pixels = rgb,
            .width = picture.width,
            .height = picture.height,
            .natural_width = whole(natural.width),
            .natural_height = whole(natural.height),
        };
    }
};

fn whole(v: f64) u32 {
    return @intFromFloat(std.math.clamp(@round(v), 1, 1e9));
}

const testing = std.testing;

test "a drawing comes out at the size asked, on white, and what is not one is refused" {
    var artist: Artist = .init(testing.allocator, testing.io);
    defer artist.deinit();
    const source = "<svg xmlns='http://www.w3.org/2000/svg' width='200' height='100'><rect width='100' height='100' fill='#f00'/>" ++
        "<image href='file:///etc/hostname' width='10' height='10'/><script>x()</script></svg>";
    try testing.expect(looksLikeSvg(source) and looksLikeSvg("\xef\xbb\xbf <?xml version='1.0'?>") and !looksLikeSvg("\x89PNG") and !looksLikeSvg("<html>"));
    const p = try artist.draw(testing.allocator, source, 20);
    defer p.deinit(testing.allocator);
    try testing.expect(p.width == 20 and p.height == 10 and p.natural_width == 200 and p.natural_height == 100);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, p.pixels[0..3]);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, p.pixels[19 * 3 ..][0..3]);
    try testing.expectError(error.NotADrawing, artist.draw(testing.allocator, "<svg", 20));
    try testing.expectError(error.NotADrawing, artist.draw(testing.allocator, "<?xml version='1.0'?><rss/>", 20));
}
