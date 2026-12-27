//! Serving the original files of a `files` source, so a result can be opened in the browser
//! (a PDF in the browser's own viewer, an image, a text file).
//!
//! Off unless a source says `serve_originals = true`. A file is only ever read from below the
//! source's own folder: its address (taken from the index, never from the request) is decoded,
//! resolved through symbolic links, and must lie inside the resolved folder.
//!
//! What is shown inline is limited to types that cannot run script on our origin: PDF (the
//! browser's viewer runs it in its own sandbox), common images, and plain text. HTML, SVG and
//! everything else is offered as a download, or as plain text, never as a page.

const std = @import("std");
const avmeta = @import("avmeta.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const retrieve = @import("retrieve.zig");

pub const Root = struct {
    /// The source (connector) name.
    connector: []const u8,
    /// The folder the source reads, as configured.
    base: []const u8,
    /// Where the PDFs that the source's Markdown was made from are (`pdf_dir`), in the same folders under the same
    /// names. Null: beside the Markdown.
    pdfs: ?[]const u8 = null,
};

pub const Error = error{
    /// The source does not serve originals, or the address is not a local file.
    NotServed,
    NotFound,
    /// Resolves to somewhere outside the source's folder.
    Forbidden,
    TooLarge,
    Io,
    OutOfMemory,
};

pub const Served = struct {
    bytes: []const u8,
    content_type: []const u8,
    /// Shown in the browser; otherwise offered as a download.
    inline_view: bool,
    /// The file's name, for the download.
    filename: []const u8,
};

pub const picture_mark = "#image=";
const max_drawing = 3;

/// Remembers where the pictures sit in the Markdown files asked for lately. A page with hundreds of pictures asks
/// for each one separately, and reading a file of hundreds of megabytes every time would be far too slow.
pub const Pictures = struct {
    gpa: Allocator,
    /// Held while a file is scanned too, so that the many requests of one page scan it once.
    mutex: Io.Mutex = .init,
    slots: [16]?Entry = @splat(null),
    next: usize = 0,
    /// How many files have been scanned.
    scans: u64 = 0,
    /// How many PDF pages are being drawn now.
    drawing: std.atomic.Value(u32) = .init(0),

    const Entry = struct { path: []u8, size: u64, mtime: i96, spans: []retrieve.Span };

    pub fn deinit(self: *Pictures) void {
        for (&self.slots) |*slot| self.free(slot);
    }

    fn free(self: *Pictures, slot: *?Entry) void {
        const e = slot.* orelse return;
        self.gpa.free(e.path);
        self.gpa.free(e.spans);
        slot.* = null;
    }

    /// The place of picture `n` of the open file, or null if it has no such picture.
    fn span(self: *Pictures, io: Io, found: Found, n: usize) Error!?retrieve.Span {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.slots) |slot| if (slot) |e| {
            if (e.size == found.size and e.mtime == found.mtime and std.mem.eql(u8, e.path, found.path))
                return if (n < e.spans.len) e.spans[n] else null;
        };
        const bytes = try readAll(io, self.gpa, found);
        defer self.gpa.free(bytes);
        const spans = try retrieve.inlineImageSpans(self.gpa, bytes);
        errdefer self.gpa.free(spans);
        const path = try self.gpa.dupe(u8, found.path);
        const slot = &self.slots[self.next];
        self.next = (self.next + 1) % self.slots.len;
        self.free(slot);
        slot.* = .{ .path = path, .size = found.size, .mtime = found.mtime, .spans = spans };
        self.scans += 1;
        return if (n < spans.len) spans[n] else null;
    }
};

/// An original that passed every check, still open.
const Found = struct { file: Io.File, path: []const u8, size: u64, mtime: i96, limit: u64 };

fn readAll(io: Io, gpa: Allocator, found: Found) Error![]u8 {
    var buf: [16 * 1024]u8 = undefined;
    var fr = found.file.reader(io, &buf);
    return fr.interface.allocRemaining(gpa, .limited(found.limit)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        error.ReadFailed => return error.Io,
    };
}

/// An original to be sent from the open file, so that it is never held in memory whole. The caller closes it.
pub const Stream = struct { file: Io.File, size: u64, content_type: []const u8, inline_view: bool, filename: []const u8 };

pub const Service = struct {
    io: Io,
    roots: []const Root,
    /// Largest file served, in bytes. A response is built in memory.
    max_bytes: u64 = 64 * 1024 * 1024,
    /// The limit for Markdown, whose inline pictures are read back from the file (see the files connector), and for
    /// sending one whole.
    max_markdown_bytes: u64 = 512 * 1024 * 1024,
    /// The largest whole PDF sent.
    max_pdf_bytes: u64 = 512 * 1024 * 1024,
    /// Without it every picture request reads and scans the whole file.
    pictures: ?*Pictures = null,

    pub fn rootFor(self: *const Service, connector: []const u8) ?Root {
        for (self.roots) |r| if (std.mem.eql(u8, r.connector, connector)) return r;
        return null;
    }

    /// True if `connector` serves originals and `url` is a local file address.
    pub fn serves(self: *const Service, connector: []const u8, url: []const u8) bool {
        return self.rootFor(connector) != null and std.mem.startsWith(u8, url, "file://");
    }

    pub fn read(self: *const Service, arena: Allocator, connector: []const u8, url: []const u8) Error!Served {
        // `book.md#image=3` is one picture inside a book. A `#` of a file's own name is written as `%23`.
        if (std.mem.indexOf(u8, url, picture_mark)) |at| {
            const n = std.fmt.parseInt(usize, url[at + picture_mark.len ..], 10) catch return error.NotFound;
            const image = try self.picture(arena, connector, url[0..at], n) orelse return error.NotFound;
            const book = url[(std.mem.lastIndexOfScalar(u8, url[0..at], '/') orelse 0) + 1 .. at];
            const name = try std.fmt.allocPrint(arena, "{s}-{d}.{s}", .{ book, n + 1, image.mime["image/".len..] });
            return .{ .bytes = image.bytes, .content_type = image.mime, .inline_view = true, .filename = name };
        }
        const found = try self.open(arena, connector, url);
        defer found.file.close(self.io);
        // Held in memory: only `stream` sends anything larger, a book in Markdown included.
        if (found.size > self.max_bytes) return error.TooLarge;
        const bytes = try readAll(self.io, arena, found);
        const name = if (std.mem.lastIndexOfScalar(u8, found.path, '/')) |i| found.path[i + 1 ..] else found.path;
        const kind = classify(name);
        return .{ .bytes = bytes, .content_type = kind.content_type, .inline_view = kind.inline_view, .filename = name };
    }

    /// Like `read`, for a whole file that is to be sent as it is read.
    pub fn stream(self: *const Service, arena: Allocator, connector: []const u8, url: []const u8) Error!Stream {
        const found = try self.open(arena, connector, url);
        const name = if (std.mem.lastIndexOfScalar(u8, found.path, '/')) |i| found.path[i + 1 ..] else found.path;
        const kind = classify(name);
        return .{ .file = found.file, .size = found.size, .content_type = kind.content_type, .inline_view = kind.inline_view, .filename = name };
    }

    /// The real path of the PDF a document came from: the file itself, or for `a/b.md` the `a/b.pdf` under the
    /// source's `pdfs` folder. Null if there is none. Like every original it must lie inside its folder.
    pub fn pdfPath(self: *const Service, arena: Allocator, connector: []const u8, url: []const u8) Allocator.Error!?[]const u8 {
        const root = self.rootFor(connector) orelse return null;
        if (!std.mem.startsWith(u8, url, "file://")) return null;
        const bare = url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
        const path = try decodePath(arena, bare["file://".len..]);
        if (path.len == 0 or path[0] != '/') return null;
        const dir = Io.Dir.cwd();
        const real_root = dir.realPathFileAlloc(self.io, root.base, arena) catch return null;
        const real_file = dir.realPathFileAlloc(self.io, path, arena) catch return null;
        if (!within(real_root, real_file) or real_file.len <= real_root.len) return null;
        if (std.ascii.endsWithIgnoreCase(real_file, ".pdf")) return real_file;
        if (!std.ascii.endsWithIgnoreCase(real_file, ".md")) return null;
        const pdf_dir = dir.realPathFileAlloc(self.io, root.pdfs orelse root.base, arena) catch return null;
        const rel = std.mem.trimStart(u8, real_file[real_root.len .. real_file.len - ".md".len], "/");
        for ([_][]const u8{ ".pdf", ".PDF" }) |ext| {
            const want = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ pdf_dir, rel, ext });
            const real = dir.realPathFileAlloc(self.io, want, arena) catch continue;
            if (within(pdf_dir, real)) return real;
        }
        return null;
    }

    /// When the file behind `url` (its PDF, when a picture of it is drawn from one) was last written, renamed or
    /// replaced: the change time, which a copy that keeps the old modification time still moves. Null when unknown.
    pub fn changedAt(self: *const Service, arena: Allocator, connector: []const u8, url: []const u8) Allocator.Error!?i96 {
        const root = self.rootFor(connector) orelse return null;
        if (!std.mem.startsWith(u8, url, "file://")) return null;
        const bare = url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
        const path = (try self.pdfPath(arena, connector, url)) orelse blk: {
            const named = try decodePath(arena, bare["file://".len..]);
            const real_root = Io.Dir.cwd().realPathFileAlloc(self.io, root.base, arena) catch return null;
            const real = Io.Dir.cwd().realPathFileAlloc(self.io, named, arena) catch return null;
            if (!within(real_root, real)) return null;
            break :blk real;
        };
        const st = Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        return st.ctime.nanoseconds;
    }

    /// Page `page` (from 1) of the PDF at `path` (from `pdfPath`) as a PNG, drawn by `pdftoppm`. One page is small
    /// however large the book is.
    pub fn pdfPage(self: *const Service, arena: Allocator, path: []const u8, page: u32) (Error || error{Busy})![]const u8 {
        if (page == 0) return error.NotFound;
        if (self.pictures) |p| {
            if (p.drawing.fetchAdd(1, .acquire) >= max_drawing) {
                _ = p.drawing.fetchSub(1, .release);
                return error.Busy;
            }
        }
        defer if (self.pictures) |p| {
            _ = p.drawing.fetchSub(1, .release);
        };
        var num: [12]u8 = undefined;
        const n = std.fmt.bufPrint(&num, "{d}", .{page}) catch unreachable;
        const r = std.process.run(arena, self.io, .{
            .argv = &.{ "pdftoppm", "-f", n, "-l", n, "-r", "100", "-png", "-singlefile", path },
            .stdout_limit = .limited(32 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Io,
        };
        // A page past the end gives no picture.
        if (!std.mem.startsWith(u8, r.stdout, "\x89PNG")) return error.NotFound;
        return r.stdout;
    }

    /// The whole PDF at `path` (from `pdfPath`), for the browser's own viewer.
    pub fn wholePdf(self: *const Service, arena: Allocator, path: []const u8) Error!Stream {
        var file = Io.Dir.cwd().openFile(self.io, path, .{}) catch return error.NotFound;
        errdefer file.close(self.io);
        const st = file.stat(self.io) catch return error.Io;
        if (st.size > self.max_pdf_bytes) return error.TooLarge;
        const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
        return .{ .file = file, .size = st.size, .content_type = "application/pdf", .inline_view = true, .filename = try arena.dupe(u8, name) };
    }

    /// Picture `n` embedded in a Markdown original, or null if there is none (see `retrieve.nthInlineImage`).
    pub fn picture(self: *const Service, arena: Allocator, connector: []const u8, url: []const u8, n: usize) Error!?retrieve.Image {
        const found = try self.open(arena, connector, url);
        defer found.file.close(self.io);
        const cache = self.pictures orelse return retrieve.nthInlineImage(arena, try readAll(self.io, arena, found), n);
        const at = try cache.span(self.io, found, n) orelse return null;
        const part = try arena.alloc(u8, at.len);
        const got = found.file.readPositionalAll(self.io, part, at.start) catch return error.Io;
        return retrieve.nthInlineImage(arena, part[0..got], 0);
    }

    fn open(self: *const Service, arena: Allocator, connector: []const u8, url: []const u8) Error!Found {
        const root = self.rootFor(connector) orelse return error.NotServed;
        if (!std.mem.startsWith(u8, url, "file://")) return error.NotServed;
        // `#page=N` names a work inside a file.
        const path = try decodePath(arena, url["file://".len .. std.mem.indexOfScalar(u8, url, '#') orelse url.len]);
        if (path.len == 0 or path[0] != '/') return error.NotServed;

        const dir = Io.Dir.cwd();
        const real_root = dir.realPathFileAlloc(self.io, root.base, arena) catch return error.NotFound;
        const real_file = dir.realPathFileAlloc(self.io, path, arena) catch return error.NotFound;
        if (!within(real_root, real_file)) return error.Forbidden;

        var file = dir.openFile(self.io, real_file, .{}) catch return error.NotFound;
        errdefer file.close(self.io);
        const st = file.stat(self.io) catch return error.Io;
        if (st.kind != .file) return error.NotFound;
        const limit = if (std.ascii.endsWithIgnoreCase(real_file, ".md")) @max(self.max_bytes, self.max_markdown_bytes) else self.max_bytes;
        if (st.size > limit) return error.TooLarge;
        return .{ .file = file, .path = real_file, .size = st.size, .mtime = st.mtime.nanoseconds, .limit = limit };
    }
};

/// True if `file` is `root` itself or below it (both already resolved).
pub fn within(root: []const u8, file: []const u8) bool {
    if (root.len == 0) return false;
    var r = root;
    while (r.len > 1 and r[r.len - 1] == '/') r = r[0 .. r.len - 1];
    if (std.mem.eql(u8, r, "/")) return file.len > 0 and file[0] == '/';
    if (!std.mem.startsWith(u8, file, r)) return false;
    return file.len == r.len or file[r.len] == '/';
}

/// Percent-decodes a path from a `file://` address.
fn decodePath(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                try out.append(arena, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(arena, s[i]);
    }
    return out.items;
}

const Kind = struct { content_type: []const u8, inline_view: bool };

fn classify(name: []const u8) Kind {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return .{ .content_type = "application/octet-stream", .inline_view = false };
    var buf: [12]u8 = undefined;
    // Sound and video are played by the browser's own player, which runs nothing from the file.
    if (avmeta.formatOf(name)) |f| return .{ .content_type = f.content_type, .inline_view = true };
    const ext_raw = name[dot + 1 ..];
    if (ext_raw.len == 0 or ext_raw.len > buf.len) return .{ .content_type = "application/octet-stream", .inline_view = false };
    const ext = std.ascii.lowerString(&buf, ext_raw);
    const table = [_]struct { []const u8, []const u8, bool }{
        .{ "pdf", "application/pdf", true },
        .{ "png", "image/png", true },
        .{ "jpg", "image/jpeg", true },
        .{ "jpeg", "image/jpeg", true },
        .{ "gif", "image/gif", true },
        .{ "webp", "image/webp", true },
        .{ "bmp", "image/bmp", true },
        // Text is shown as plain text, whatever it claims to be (Markdown, HTML and so on),
        // so nothing in it can act as a page of ours.
        .{ "txt", "text/plain; charset=utf-8", true },
        .{ "md", "text/plain; charset=utf-8", true },
        .{ "markdown", "text/plain; charset=utf-8", true },
        .{ "log", "text/plain; charset=utf-8", true },
        .{ "csv", "text/plain; charset=utf-8", true },
        .{ "json", "text/plain; charset=utf-8", true },
        .{ "xml", "text/plain; charset=utf-8", true },
        .{ "html", "text/plain; charset=utf-8", true },
        .{ "htm", "text/plain; charset=utf-8", true },
        .{ "rst", "text/plain; charset=utf-8", true },
        .{ "org", "text/plain; charset=utf-8", true },
        .{ "toml", "text/plain; charset=utf-8", true },
        .{ "yaml", "text/plain; charset=utf-8", true },
        .{ "yml", "text/plain; charset=utf-8", true },
    };
    for (table) |row| if (std.mem.eql(u8, ext, row[0])) return .{ .content_type = row[1], .inline_view = row[2] };
    return .{ .content_type = "application/octet-stream", .inline_view = false };
}

/// A `content-disposition` value for `name`: the name is reduced to safe characters, with the
/// full name in the RFC 6266 `filename*` form.
pub fn dispositionFor(arena: Allocator, inline_view: bool, name: []const u8) Allocator.Error![]const u8 {
    var ascii: std.ArrayList(u8) = .empty;
    var pct: std.ArrayList(u8) = .empty;
    for (name) |b| {
        const plain = std.ascii.isAlphanumeric(b) or b == '.' or b == '-' or b == '_';
        try ascii.append(arena, if (plain) b else '_');
        if (plain) try pct.append(arena, b) else try pct.print(arena, "%{X:0>2}", .{b});
    }
    return std.fmt.allocPrint(arena, "{s}; filename=\"{s}\"; filename*=UTF-8''{s}", .{ if (inline_view) "inline" else "attachment", ascii.items, pct.items });
}

const testing = std.testing;

test "within: only the folder itself and what is below it" {
    try testing.expect(within("/home/me/notes", "/home/me/notes/a.pdf"));
    try testing.expect(within("/home/me/notes/", "/home/me/notes/sub/a.pdf"));
    try testing.expect(within("/home/me/notes", "/home/me/notes"));
    try testing.expect(!within("/home/me/notes", "/home/me/notes2/a.pdf")); // a sibling that shares a prefix
    try testing.expect(!within("/home/me/notes", "/home/me/other/a.pdf"));
    try testing.expect(!within("/home/me/notes", "/home/me"));
    try testing.expect(!within("", "/x"));
    try testing.expect(within("/", "/etc/passwd")); // the root folder is the whole file system: only if configured so
}

test "decoding a file address" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("/home/me/my notes/a#b.txt", try decodePath(arena.allocator(), "/home/me/my%20notes/a%23b.txt"));
    try testing.expectEqualStrings("/a%zz/b%", try decodePath(arena.allocator(), "/a%zz/b%"));
}

test "types: what may be shown and what is only a download" {
    try testing.expect(classify("report.PDF").inline_view);
    try testing.expectEqualStrings("application/pdf", classify("report.PDF").content_type);
    try testing.expectEqualStrings("image/png", classify("a.png").content_type);
    // Markup is text, never a page.
    try testing.expectEqualStrings("text/plain; charset=utf-8", classify("page.html").content_type);
    try testing.expectEqualStrings("text/plain; charset=utf-8", classify("x.md").content_type);
    // SVG can carry script: a download. So can anything unknown.
    try testing.expect(!classify("logo.svg").inline_view);
    try testing.expect(!classify("doc.docx").inline_view);
    try testing.expect(!classify("noext").inline_view);
    try testing.expectEqualStrings("video/mp4", classify("Talk.MP4").content_type);
    try testing.expect(classify("talk.ogg").inline_view);
    try testing.expect(!classify("trailing.").inline_view);
}

test "content-disposition names are safe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try dispositionFor(arena.allocator(), true, "my \"file\"\r\nX: y.pdf");
    try testing.expectEqualStrings("inline; filename=\"my__file___X__y.pdf\"; filename*=UTF-8''my%20%22file%22%0D%0AX%3A%20y.pdf", v);
    try testing.expect(std.mem.indexOfAny(u8, v, "\r\n") == null);
}

fn makeTree(tmp: *testing.TmpDir) !void {
    try tmp.dir.createDirPath(testing.io, "notes/sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes/a.pdf", .data = "%PDF-1.4 fake" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes/sub/b.txt", .data = "hello" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes/big.bin", .data = "0123456789" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "outside" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes2.txt", .data = "sibling" });
    try tmp.dir.symLink(testing.io, "../secret.txt", "notes/link.txt", .{});
}

test "reads files below the folder; refuses everything else" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeTree(&tmp);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const abs = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const base = try std.fmt.allocPrint(a, "{s}/notes", .{abs});
    const roots = [_]Root{.{ .connector = "notes", .base = base }};
    const svc: Service = .{ .io = testing.io, .roots = &roots, .max_bytes = 100 };

    const pdf = try svc.read(a, "notes", try std.fmt.allocPrint(a, "file://{s}/a.pdf", .{base}));
    try testing.expectEqualStrings("%PDF-1.4 fake", pdf.bytes);
    try testing.expectEqualStrings("application/pdf", pdf.content_type);
    try testing.expect(pdf.inline_view);
    try testing.expectEqualStrings("a.pdf", pdf.filename);
    const txt = try svc.read(a, "notes", try std.fmt.allocPrint(a, "file://{s}/sub/b.txt", .{base}));
    try testing.expectEqualStrings("hello", txt.bytes);

    // Outside the folder, by path, by `..`, through a symbolic link, and a sibling with the same prefix.
    for ([_][]const u8{ "{s}/../secret.txt", "{s}/sub/../../secret.txt", "{s}/link.txt", "{s}2.txt" }) |pat| {
        const u = try std.fmt.allocPrint(a, "file://{s}", .{try std.mem.replaceOwned(u8, a, pat, "{s}", base)});
        errdefer std.debug.print("url: {s}\n", .{u});
        if (svc.read(a, "notes", u)) |_| return error.TestUnexpectedResult else |e| try testing.expect(e == error.Forbidden or e == error.NotFound);
    }
    // Not served: another source, a web address, a missing file.
    try testing.expectError(error.NotServed, svc.read(a, "other", "file:///etc/passwd"));
    try testing.expectError(error.NotServed, svc.read(a, "notes", "https://example.org/a.pdf"));
    try testing.expectError(error.NotFound, svc.read(a, "notes", try std.fmt.allocPrint(a, "file://{s}/nope.pdf", .{base})));
    try testing.expectError(error.NotFound, svc.read(a, "notes", try std.fmt.allocPrint(a, "file://{s}/sub", .{base}))); // a directory
    // Too big.
    const small: Service = .{ .io = testing.io, .roots = &roots, .max_bytes = 5 };
    try testing.expectError(error.TooLarge, small.read(a, "notes", try std.fmt.allocPrint(a, "file://{s}/big.bin", .{base})));
}

test "a picture is found from a remembered place; the file is scanned once, and again when it changes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "R0lG" is "GIF", "UE5H" is "PNG".
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.md", .data = "# B\n\n![](data:image/gif;base64,R0lG)\n\ntext ![x](data:image/png;base64,UE5H)\n" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const roots = [_]Root{.{ .connector = "books", .base = base }};
    var cache: Pictures = .{ .gpa = testing.allocator };
    defer cache.deinit();
    const svc: Service = .{ .io = testing.io, .roots = &roots, .pictures = &cache };
    const url = try std.fmt.allocPrint(a, "file://{s}/b.md", .{base});

    try testing.expectEqualStrings("PNG", (try svc.picture(a, "books", url, 1)).?.bytes);
    try testing.expectEqualStrings("GIF", (try svc.picture(a, "books", url, 0)).?.bytes);
    try testing.expect(try svc.picture(a, "books", url, 2) == null);
    const one = try svc.read(a, "books", try std.fmt.allocPrint(a, "{s}#image=1", .{url}));
    try testing.expectEqualStrings("PNG", one.bytes);
    try testing.expectEqualStrings("image/png", one.content_type);
    try testing.expectEqualStrings("b.md-2.png", one.filename);
    try testing.expectEqual(@as(u64, 1), cache.scans);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.md", .data = "![](data:image/png;base64,UE5H)" });
    try testing.expectEqualStrings("PNG", (try svc.picture(a, "books", url, 0)).?.bytes);
    try testing.expectEqual(@as(u64, 2), cache.scans);
}

test "the PDF of a converted book is found in the folder that mirrors it, and nowhere else" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "md/law");
    try tmp.dir.createDirPath(testing.io, "lib/law");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "md/law/jury.md", .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "md/law/alone.md", .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/law/jury.pdf", .data = "%PDF-1.4" });
    const abs = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const roots = [_]Root{.{ .connector = "books", .base = try std.fmt.allocPrint(a, "{s}/md", .{abs}), .pdfs = try std.fmt.allocPrint(a, "{s}/lib", .{abs}) }};
    const svc: Service = .{ .io = testing.io, .roots = &roots };
    const found = (try svc.pdfPath(a, "books", try std.fmt.allocPrint(a, "file://{s}/md/law/jury.md", .{abs}))).?;
    try testing.expect(std.mem.endsWith(u8, found, "/lib/law/jury.pdf"));
    const sent = try svc.wholePdf(a, found);
    defer sent.file.close(testing.io);
    try testing.expectEqual(@as(u64, 8), sent.size);
    try testing.expect(try svc.pdfPath(a, "books", try std.fmt.allocPrint(a, "file://{s}/md/law/alone.md", .{abs})) == null);
    try testing.expect(try svc.pdfPath(a, "books", try std.fmt.allocPrint(a, "file://{s}/lib/law/jury.pdf", .{abs})) == null);
    try testing.expect(try svc.pdfPath(a, "other", try std.fmt.allocPrint(a, "file://{s}/md/law/jury.md", .{abs})) == null);
}
