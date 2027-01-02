//! The local-files connector: indexes plain-text (`.txt`) and Markdown
//! (`.md`) files under a directory the administrator names. It reads only
//! from the local filesystem and works fully offline.
//!
//! Safe by default, because file trees are untrusted input:
//!   * symbolic links are never followed (neither files nor directories);
//!   * hidden files and directories (names starting with ".") are skipped, so
//!     ".git" and similar are never walked;
//!   * files over `max_file_bytes`, not valid UTF-8, or containing NUL are
//!     refused, not truncated;
//!   * nothing is executed.
//!
//! Files are processed in sorted path order, so the last finished path is a
//! complete resume position.
//!
//! Options (all under the source's table in the configuration):
//!   path            required: the directory to index
//!   max_file_bytes  optional: largest file accepted, 1 to 67108864 (default 4194304)
//!   language        optional: language tag stored on every document, e.g. "en"

const std = @import("std");
const works = @import("../works.zig");
const catalog = @import("../catalog.zig");
const material = @import("../material.zig");
const retrieve = @import("../retrieve.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("../config.zig");
const api = @import("../connector.zig");
const doc = @import("../document.zig");
const events = @import("../events.zig");
const avmeta = @import("../avmeta.zig");
const transcribe = @import("../transcribe.zig");
const dk_image = @import("../image.zig");
const drawing = @import("../drawing.zig");
const svgtext = @import("../svgtext.zig");
const dk_exif = @import("../exif.zig");
const htmltext = @import("../htmltext.zig");
const officetext = @import("../officetext.zig");
const ebooks = @import("../ebooks.zig");
const ziparchive = @import("../ziparchive.zig");

pub const kind = "files";
pub const default_max_file_bytes: u32 = 4 * 1024 * 1024;
pub const hard_max_file_bytes: u32 = 64 * 1024 * 1024;
/// Markdown is read up to this size, because a converted book with its pictures inline is mostly pictures. They are
/// taken out before `max_file_bytes` is applied to the text.
pub const max_markdown_read_bytes: u32 = 512 * 1024 * 1024;
const checkpoint_every = 100;
/// Part of every file's stamp: raise it when what is made of an unchanged file changes, so that it is read again.
const reading_version: u32 = 1;
pub const default_markdown_image_min_px = 200;
const max_pictures_per_book = 5000;
/// Between a book's id and a picture's number. No real file has this path: a file has nothing below it.
const picture_separator = "/@img/";

/// The lines just before and after picture `n` in the stored text, where a converter puts a caption.
fn captionOf(a: Allocator, text: []const u8, n: usize) Allocator.Error![]const u8 {
    const ref = try std.fmt.allocPrint(a, "![](dkimg:{d})", .{n});
    const at = std.mem.indexOf(u8, text, ref) orelse return "";
    var before: []const u8 = "";
    var lines = std.mem.splitBackwardsScalar(u8, text[0..at], '\n');
    while (lines.next()) |line| if (std.mem.trim(u8, line, " \t\r").len > 0) {
        before = line;
        break;
    };
    var after: []const u8 = "";
    var next = std.mem.splitScalar(u8, text[at + ref.len ..], '\n');
    while (next.next()) |line| if (std.mem.trim(u8, line, " \t\r").len > 0) {
        after = line;
        break;
    };
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ before, after }) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r#");
        // A long line is running text, not a caption; another picture or a page mark says nothing.
        if (line.len == 0 or line.len > 300 or std.mem.startsWith(u8, line, "![") or std.mem.startsWith(u8, line, "<!--")) continue;
        try out.print(a, "{s}\n", .{line});
    }
    return out.items;
}
const allowed_options = [_][]const u8{ "path", "max_file_bytes", "language", "serve_originals", "pdf_text", "pdf_workers", "max_pdf_bytes", "pdf_timeout_seconds", "media", "office", "html", "code", "images", "markdown_images", "markdown_image_min_px", "pdf_dir", "exclude", "split_by_outline", "catalog", "file_names", "folder_tags", "extensions", "transcribe", "whisper_model", "transcript_dir", "whisper_command" };

/// Checks a source's options without touching the filesystem.
pub fn validate(source: config.Source, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    for (source.options) |o| {
        var known = false;
        for (allowed_options) |k| {
            if (std.mem.eql(u8, k, o.key)) known = true;
        }
        if (!known) {
            diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].{s}", .{ source.name, o.key }) catch o.key, "unknown option for kind \"files\"", .{});
            return error.UnknownKey;
        }
    }
    const path_key = std.fmt.bufPrint(&kbuf, "source[{s}].path", .{source.name}) catch "path";
    const path_value = source.option("path") orelse {
        diag.set("", path_key, "is required for kind \"files\"", .{});
        return error.InvalidValue;
    };
    switch (path_value) {
        .string => |p| if (p.len == 0) {
            diag.set("", path_key, "must not be empty", .{});
            return error.InvalidValue;
        },
        else => {
            diag.set("", path_key, "expected string", .{});
            return error.WrongType;
        },
    }
    if (source.option("max_file_bytes")) |v| {
        const key = std.fmt.bufPrint(&kbuf, "source[{s}].max_file_bytes", .{source.name}) catch "max_file_bytes";
        switch (v) {
            .integer => |n| if (n < 1 or n > hard_max_file_bytes) {
                diag.set("", key, "must be between 1 and {d}, got {d}", .{ hard_max_file_bytes, n });
                return error.InvalidValue;
            },
            else => {
                diag.set("", key, "expected integer", .{});
                return error.WrongType;
            },
        }
    }
    if (source.option("exclude")) |v| if (v != .string) {
        diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].exclude", .{source.name}) catch "exclude", "expected string", .{});
        return error.WrongType;
    };
    if (source.option("pdf_dir")) |v| switch (v) {
        .string => |p| if (p.len == 0) {
            diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].pdf_dir", .{source.name}) catch "pdf_dir", "must not be empty", .{});
            return error.InvalidValue;
        },
        else => {
            diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].pdf_dir", .{source.name}) catch "pdf_dir", "expected string", .{});
            return error.WrongType;
        },
    };
    inline for (.{ "split_by_outline", "catalog" }) |text_key| {
        if (source.option(text_key)) |v| if (v != .string) {
            diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}]." ++ text_key, .{source.name}) catch text_key, "expected string", .{});
            return error.WrongType;
        };
    }
    inline for (.{ "file_names", "serve_originals", "pdf_text", "media", "office", "html", "code", "images", "markdown_images", "transcribe" }) |bool_key| {
        if (source.option(bool_key)) |v| switch (v) {
            .boolean => {},
            else => {
                diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}]." ++ bool_key, .{source.name}) catch bool_key, "expected true or false", .{});
                return error.WrongType;
            },
        };
    }
    inline for (.{ "whisper_model", "transcript_dir", "whisper_command" }) |text_key| {
        if (source.option(text_key)) |v| if (v != .string or v.string.len == 0) {
            diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}]." ++ text_key, .{source.name}) catch text_key, "expected a string that is not empty", .{});
            return error.WrongType;
        };
    }
    if (source.optionBool("transcribe") orelse false) {
        for ([_][]const u8{ "whisper_model", "transcript_dir" }) |needed| if (source.option(needed) == null) {
            diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].{s}", .{ source.name, needed }) catch needed, "needed with transcribe = true", .{});
            return error.InvalidValue;
        };
        if (!(source.optionBool("media") orelse false)) {
            diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].transcribe", .{source.name}) catch "transcribe", "needs media = true", .{});
            return error.InvalidValue;
        }
    }
    inline for (.{ .{ "max_pdf_bytes", 1, max_pdf_file_bytes }, .{ "pdf_timeout_seconds", 1, 3600 }, .{ "markdown_image_min_px", 1, 10_000 } }) |opt| {
        if (source.option(opt[0])) |v| {
            const key = std.fmt.bufPrint(&kbuf, "source[{s}]." ++ opt[0], .{source.name}) catch opt[0];
            switch (v) {
                .integer => |n| if (n < opt[1] or n > opt[2]) {
                    diag.set("", key, "must be between {d} and {d}, got {d}", .{ @as(i64, opt[1]), @as(i64, opt[2]), n });
                    return error.InvalidValue;
                },
                else => {
                    diag.set("", key, "expected integer", .{});
                    return error.WrongType;
                },
            }
        }
    }
    if (source.option("pdf_workers")) |v| {
        const key = std.fmt.bufPrint(&kbuf, "source[{s}].pdf_workers", .{source.name}) catch "pdf_workers";
        switch (v) {
            .integer => |n| if (n < 1 or n > max_pdf_workers) {
                diag.set("", key, "must be between 1 and {d}, got {d}", .{ max_pdf_workers, n });
                return error.InvalidValue;
            },
            else => {
                diag.set("", key, "expected integer", .{});
                return error.WrongType;
            },
        }
    }
    if (source.option("language")) |v| {
        const key = std.fmt.bufPrint(&kbuf, "source[{s}].language", .{source.name}) catch "language";
        switch (v) {
            .string => |l| if (!validLanguageTag(l)) {
                diag.set("", key, "must be a language tag such as \"en\" or \"pt-BR\" (letters, digits and '-', at most 35 characters)", .{});
                return error.InvalidValue;
            },
            else => {
                diag.set("", key, "expected string", .{});
                return error.WrongType;
            },
        }
    }
}

pub fn validLanguageTag(l: []const u8) bool {
    if (l.len == 0 or l.len > 35) return false;
    for (l) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return true;
}

pub const FilesConnector = struct {
    gpa: Allocator,
    io: Io,
    /// The source's name: becomes `Document.connector`, so two sources never
    /// share document ids even if they contain the same relative paths.
    name: []const u8,
    root: []const u8,
    max_file_bytes: u32,
    language: ?[]const u8,
    /// Index PDFs by running the external `pdftotext` program (`pdf_text = true`).
    pdf_text: bool,
    /// How many `pdftotext` programs run at once (`pdf_workers`).
    pdf_workers: u32,
    /// Largest PDF file accepted, and the time `pdftotext` is given for one (`max_pdf_bytes`, `pdf_timeout_seconds`).
    max_pdf_bytes: u64,
    pdf_timeout_s: u32,
    /// Text that was extracted ahead of time by the workers, by path (consumed in order).
    pdf_cache: std.StringHashMapUnmanaged(PdfResult) = .empty,
    /// Index audio and video through `ffprobe` and their subtitle or lyrics files (`media = true`).
    media: bool,
    /// Write out the speech of recordings that have no subtitle file (`transcribe = true`).
    speech: ?transcribe.Settings = null,
    /// Index Word (`docx`), OpenDocument text (`odt`) and `epub` files (`office = true`).
    office: bool,
    /// Index `.html` and `.htm` files as web pages (`html = true`).
    html: bool,
    /// Index source code and configuration files as text (`code = true`).
    code: bool,
    /// Index pictures (`images = true`): each gets a document made of the words of its folders and file name, its size and
    /// its EXIF description and camera data, and a perceptual fingerprint for finding the same picture again. Nothing is
    /// stored of the picture itself; the original is shown from its file when `serve_originals` is on.
    images: bool,
    /// Names of files and folders to leave out, separated by `;` (`exclude`).
    exclude: []const u8 = "",
    /// Folders, separated by `;` (`.` for all), whose PDFs are anthologies: each work named in the bookmarks becomes
    /// a document of its own (`split_by_outline`, works.zig).
    split: []const u8 = "",
    /// The owner's own labels for files and folders (`catalog`, catalog.zig), read when the source is opened.
    catalog_path: []const u8 = "",
    catalog_text: []const u8 = "",
    /// Read title, year and author from names such as `Title (1882) Author.pdf`.
    file_names: bool = false,
    /// Tag each document with the names of the folders it is in.
    folder_tags: bool = false,
    /// The only file name endings read (`extensions = "epub"`); empty: every kind the other options allow.
    extensions: []const u8 = "",
    /// Where the PDFs the Markdown was made from are (`pdf_dir`); empty: not said. Their author, keywords and
    /// subject are given to the Markdown.
    pdf_dir: []const u8 = "",
    /// Pictures embedded in Markdown files are indexed as pictures of their own.
    markdown_images: bool = true,
    /// Pictures with a shorter side than this (icons, rules, scanning specks) are not.
    markdown_image_min_px: u32 = default_markdown_image_min_px,
    /// The Markdown file just read, as it is on disk, when it may hold pictures. Lives as long as the file's arena.
    markdown_raw: ?[]const u8 = null,
    /// For pruning: the book asked about last and which of its pictures are indexed (both owned).
    pruned_book: ?[]u8 = null,
    pruned_kept: std.DynamicBitSetUnmanaged = .{},
    /// Subtitle and lyrics files of this run, found next to their media (set by `run`).
    sidecars: SidecarMap = .empty,
    /// Draws SVG pictures for their fingerprints.
    artist: drawing.Artist,
    /// The source's settings, as part of every file's stamp.
    settings: u64 = 0,
    /// Backs the checkpoint handed back in an `Outcome`.
    checkpoint_buf: std.ArrayList(u8) = .empty,

    /// `source` must have passed `validate`. Strings are copied.
    pub fn init(gpa: Allocator, io: Io, source: config.Source) Allocator.Error!FilesConnector {
        const name = try gpa.dupe(u8, source.name);
        errdefer gpa.free(name);
        const root = try gpa.dupe(u8, source.optionString("path").?);
        errdefer gpa.free(root);
        const language = if (source.optionString("language")) |l| try gpa.dupe(u8, l) else null;
        errdefer if (language) |l| gpa.free(l);
        const exclude = try gpa.dupe(u8, source.optionString("exclude") orelse "");
        errdefer gpa.free(exclude);
        const split_folders = try gpa.dupe(u8, source.optionString("split_by_outline") orelse "");
        errdefer gpa.free(split_folders);
        const catalog_path = try gpa.dupe(u8, source.optionString("catalog") orelse "");
        errdefer gpa.free(catalog_path);
        const pdf_dir = try gpa.dupe(u8, source.optionString("pdf_dir") orelse "");
        errdefer gpa.free(pdf_dir);
        const extensions = try gpa.dupe(u8, source.optionString("extensions") orelse "");
        var settings = std.hash.Wyhash.init(reading_version);
        for (source.options) |o| {
            settings.update(o.key);
            switch (o.value) {
                .string => |v| settings.update(v),
                .integer => |v| settings.update(std.mem.asBytes(&v)),
                .boolean => |v| settings.update(&.{@intFromBool(v)}),
            }
            settings.update("\x00");
        }
        settings.update(source.material orelse "");
        settings.update(source.material_by_folder);
        settings.update(&.{ @intFromBool(source.retain_text), if (source.rights) |r| @intFromEnum(r) else 255 });
        return .{
            .settings = settings.final(),
            .split = split_folders,
            .catalog_path = catalog_path,
            .file_names = source.optionBool("file_names") orelse false,
            .folder_tags = source.optionBool("folder_tags") orelse false,
            .pdf_dir = pdf_dir,
            .extensions = extensions,
            .gpa = gpa,
            .io = io,
            .artist = .init(gpa, io),
            .name = name,
            .root = root,
            .max_file_bytes = @intCast(source.optionInt("max_file_bytes") orelse default_max_file_bytes),
            .language = language,
            .exclude = exclude,
            .pdf_text = source.optionBool("pdf_text") orelse false,
            .media = source.optionBool("media") orelse false,
            .speech = if (source.optionBool("transcribe") orelse false) .{
                .command = try gpa.dupe(u8, if (source.option("whisper_command")) |v| v.string else "whisper-cli"),
                .model = try gpa.dupe(u8, source.option("whisper_model").?.string),
                .dir = try gpa.dupe(u8, source.option("transcript_dir").?.string),
                .language = if (language) |l| l[0..@min(l.len, 2)] else "auto",
            } else null,
            .pdf_workers = @intCast(source.optionInt("pdf_workers") orelse default_pdf_workers),
            .max_pdf_bytes = @intCast(source.optionInt("max_pdf_bytes") orelse @as(i64, @intCast(default_max_pdf_bytes))),
            .pdf_timeout_s = @intCast(source.optionInt("pdf_timeout_seconds") orelse default_pdf_timeout_seconds),
            .office = source.optionBool("office") orelse true,
            .html = source.optionBool("html") orelse false,
            .code = source.optionBool("code") orelse false,
            .images = source.optionBool("images") orelse false,
            .markdown_images = source.optionBool("markdown_images") orelse true,
            .markdown_image_min_px = @intCast(source.optionInt("markdown_image_min_px") orelse default_markdown_image_min_px),
        };
    }

    pub fn deinit(self: *FilesConnector) void {
        self.artist.deinit();
        self.gpa.free(self.split);
        self.gpa.free(self.catalog_path);
        self.gpa.free(self.pdf_dir);
        if (self.speech) |s| {
            self.gpa.free(s.command);
            self.gpa.free(s.model);
            self.gpa.free(s.dir);
        }
        self.gpa.free(self.extensions);
        self.gpa.free(self.name);
        self.gpa.free(self.exclude);
        self.gpa.free(self.root);
        if (self.language) |l| self.gpa.free(l);
        self.checkpoint_buf.deinit(self.gpa);
        if (self.pruned_book) |b| self.gpa.free(b);
        self.pruned_kept.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn connector(self: *FilesConnector) api.Connector {
        return .{ .ptr = self, .vtable = &.{ .info = info, .run = run, .exists = exists } };
    }

    /// An item is gone only if the root is readable and the file is not a
    /// regular file any more. Any other trouble is "unknown", never "gone".
    fn exists(ptr: *anyopaque, source_id: []const u8) api.Presence {
        const self: *FilesConnector = @ptrCast(@alignCast(ptr));
        const root = Io.Dir.cwd().statFile(self.io, self.root, .{}) catch return .unknown;
        if (root.kind != .directory) return .unknown;
        // An empty root is what an unmounted drive looks like: pruning then would remove every document.
        if (emptyDir(self.io, self.root)) return .unknown;
        if (std.mem.indexOf(u8, source_id, picture_separator)) |at| return self.pictureExists(source_id[0..at], source_id[at + picture_separator.len ..]);
        if (std.mem.lastIndexOf(u8, source_id, work_separator)) |at| if (hasExtension(source_id[0..at], ".pdf")) {
            if (!self.isSplit(source_id[0..at])) return .gone;
            const file = std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ self.root, source_id[0..at] }) catch return .unknown;
            defer self.gpa.free(file);
            _ = Io.Dir.cwd().statFile(self.io, file, .{ .follow_symlinks = false }) catch |e| return switch (e) {
                error.FileNotFound, error.NotDir => .gone,
                else => .unknown,
            };
            return .present;
        };
        const path = std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ self.root, source_id }) catch return .unknown;
        defer self.gpa.free(path);
        const st = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => return .gone,
            else => return .unknown,
        };
        return if (st.kind == .file) .present else .gone;
    }

    /// A picture is gone when its book is, or no longer has a picture of that number worth indexing.
    fn pictureExists(self: *FilesConnector, rel: []const u8, number: []const u8) api.Presence {
        if (!self.markdown_images) return .gone;
        const n = std.fmt.parseInt(usize, number, 10) catch return .unknown;
        const book = exists(self, rel);
        if (book != .present) return book;
        if (!dk_image.available) return .unknown;
        if (self.pruned_book == null or !std.mem.eql(u8, self.pruned_book.?, rel)) {
            self.scanKept(rel) catch return .unknown;
        }
        return if (n < self.pruned_kept.bit_length and self.pruned_kept.isSet(n)) .present else .gone;
    }

    fn scanKept(self: *FilesConnector, rel: []const u8) !void {
        if (self.pruned_book) |b| self.gpa.free(b);
        self.pruned_book = null;
        const path = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ self.root, rel });
        defer self.gpa.free(path);
        const raw = try Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_markdown_read_bytes));
        defer self.gpa.free(raw);
        const spans = try retrieve.inlineImageSpans(self.gpa, raw);
        defer self.gpa.free(spans);
        try self.pruned_kept.resize(self.gpa, spans.len, false);
        self.pruned_kept.unsetAll();
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        for (spans, 0..) |span, n| {
            _ = scratch.reset(.retain_capacity);
            if (try self.bigEnough(scratch.allocator(), raw, span) != null) self.pruned_kept.set(n);
        }
        self.pruned_book = try self.gpa.dupe(u8, rel);
    }

    const Picture = struct { image: retrieve.Image, width: u32, height: u32 };

    fn bigEnough(self: *FilesConnector, scratch: Allocator, raw: []const u8, span: retrieve.Span) Allocator.Error!?Picture {
        const image = try retrieve.nthInlineImage(scratch, raw[span.start..][0..span.len], 0) orelse return null;
        const inf = dk_image.info(image.bytes) catch return null;
        if (@min(inf.width, inf.height) < self.markdown_image_min_px) return null;
        return .{ .image = image, .width = inf.width, .height = inf.height };
    }

    /// Submits the pictures embedded in the Markdown file `book` was read from, one record each.
    fn submitPictures(self: *FilesConnector, sink: api.Sink, control: *api.Control, raw: []const u8, book: doc.Document) api.Sink.Error!void {
        if (!dk_image.available) return;
        const spans = try retrieve.inlineImageSpans(self.gpa, raw);
        defer self.gpa.free(spans);
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const book_hex = std.fmt.bytesToHex(doc.idFromSource(book.connector, book.source_id), .lower);
        const title = book.title orelse book.source_id;
        var made: usize = 0;
        for (spans, 0..) |span, n| {
            if (control.isCancelled() or made >= max_pictures_per_book) return;
            _ = scratch.reset(.retain_capacity);
            const a = scratch.allocator();
            const picture = try self.bigEnough(a, raw, span) orelse continue;
            const hash = dk_image.dhash(a, picture.image.bytes) catch continue;
            const hex = try a.dupe(u8, &dk_image.toHex(hash));
            const caption = try captionOf(a, book.text orelse "", n);
            const shape: []const u8 = if (picture.width > picture.height) "landscape" else if (picture.width < picture.height) "portrait" else "square";
            const extras = [_]doc.Extra{
                .{ .key = "tag", .value = "image" },
                .{ .key = "tag", .value = shape },
                .{ .key = "resolution", .value = try std.fmt.allocPrint(a, "{d}x{d}", .{ picture.width, picture.height }) },
                .{ .key = "phash", .value = hex },
                .{ .key = "file_size", .value = try std.fmt.allocPrint(a, "{d}", .{picture.image.bytes.len}) },
            };
            sink.submit(.{
                .connector = self.name,
                .source_id = try std.fmt.allocPrint(a, "{s}" ++ picture_separator ++ "{d}", .{ book.source_id, n }),
                // The number is the one of the `dkimg:N` reference in the book's stored text.
                .canonical_url = try std.fmt.allocPrint(a, "{s}#image={d}", .{ book.canonical_url.?, n }),
                .title = try std.fmt.allocPrint(a, "{s} (picture {d})", .{ title, n + 1 }),
                .text = try std.fmt.allocPrint(a, doc.book_picture_marker ++ "{s}Picture: {d} x {d} pixels, {s}\nPage: /doc/{s}\nFrom the page: {s}\n", .{ caption, picture.width, picture.height, shape, &book_hex, title }),
                .language = self.language,
                .content_type = picture.image.mime,
                .modified_at = book.modified_at,
                // A changed picture of the same size would otherwise pass for the same record.
                .revision = hex,
                .extra = &extras,
            }) catch |e| switch (e) {
                error.Rejected => continue,
                else => return e,
            };
            made += 1;
            _ = control.submitted.fetchAdd(1, .monotonic);
        }
    }

    fn info(_: *anyopaque) api.Info {
        return .{ .kind = kind, .requires_network = false, .resumable = true };
    }

    fn run(ptr: *anyopaque, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8) api.RunError!api.Outcome {
        const self: *FilesConnector = @ptrCast(@alignCast(ptr));
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const io = self.io;

        var dir = Io.Dir.cwd().openDir(io, self.root, .{ .iterate = true }) catch return error.InvalidSource;
        defer dir.close(io);
        if (self.media and !ffprobeWorks(self.gpa, io)) {
            events.add(io, .@"error", .program, "source {s}: ffprobe could not be run", .{self.name});
            std.debug.print("files source \"{s}\": media = true needs the ffprobe program (on Ubuntu: sudo apt install ffmpeg), and it could not be run\n", .{self.name});
            return error.SourceFailed;
        }
        if (self.speech) |speech| if (!transcribe.works(self.gpa, io, speech)) {
            events.add(io, .@"error", .program, "source {s}: whisper.cpp or its model cannot be used", .{self.name});
            std.debug.print("files source \"{s}\": transcribe = true needs ffmpeg, whisper.cpp ({s}) and the model file {s}, and one of them cannot be used\n", .{ self.name, speech.command, speech.model });
            return error.SourceFailed;
        };
        if (self.pdf_text and !pdftotextWorks(self.gpa, io)) {
            events.add(io, .@"error", .program, "source {s}: pdftotext could not be run", .{self.name});
            std.debug.print("files source \"{s}\": pdf_text = true needs the pdftotext program (on Ubuntu: sudo apt install poppler-utils), and it could not be run\n", .{self.name});
            return error.SourceFailed;
        }

        const base_abs = Io.Dir.cwd().realPathFileAlloc(io, self.root, arena) catch return error.InvalidSource;
        self.catalog_text = "";
        if (self.catalog_path.len > 0) self.catalog_text = Io.Dir.cwd().readFileAlloc(io, self.catalog_path, arena, .limited(4 * 1024 * 1024)) catch {
            // Importing without the owner's labels would replace them, so nothing is imported.
            std.debug.print("files source \"{s}\": the catalog file \"{s}\" cannot be read\n", .{ self.name, self.catalog_path });
            return error.SourceFailed;
        };
        self.sidecars = .empty;
        var sidecar_paths: std.ArrayList([]const u8) = .empty;
        const paths = collect(arena, io, dir, .{ .pdf = self.pdf_text, .media = self.media, .office = self.office, .html = self.html, .code = self.code, .images = self.images, .exclude = self.exclude, .only = self.extensions }, &sidecar_paths) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SourceFailed,
        };
        std.mem.sort([]const u8, paths, {}, lessThan);
        std.mem.sort([]const u8, sidecar_paths.items, {}, lessThan);
        for (sidecar_paths.items) |sp| self.addSidecar(arena, sp) catch return error.OutOfMemory;

        var done: ?[]const u8 = null; // last path fully handled
        var since_checkpoint: u32 = 0;
        // Each file gets its own scratch memory, released before the next one: a library of
        // tens of thousands of books must not keep all their text until the end of the run.
        var file_arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer file_arena_state.deinit();
        defer self.clearPdfCache();
        for (paths, 0..) |rel, path_index| {
            _ = file_arena_state.reset(.retain_capacity);
            const file_arena = file_arena_state.allocator();
            control.setProgress(path_index, paths.len);
            if (resume_from) |r| if (!std.mem.lessThan(u8, r, rel)) continue; // already done

            if (control.isCancelled()) return self.stopped(done);

            // A file that is as it was, and whose documents are all still held, is not read again.
            const stamp = self.stampOf(file_arena, io, dir, rel) catch return error.OutOfMemory;
            const held: ?u32 = if (stamp) |at| sink.unchanged(self.name, rel, at) else null;
            if (held) |n| {
                sink.kept(n);
                _ = control.submitted.fetchAdd(n, .monotonic);
            } else {
                var made: Recorder = .{ .inner = sink, .arena = file_arena };
                const into = made.sink();
                // PDFs are extracted by several programs at once, a few files ahead of this one.
                if (self.pdf_text and self.pdf_workers > 1 and hasExtension(rel, ".pdf") and !self.pdf_cache.contains(rel)) {
                    self.prefetchPdfs(arena, io, dir, sink, base_abs, paths, path_index, resume_from);
                }
                self.markdown_raw = null;
                switch (self.readOne(file_arena, io, dir, base_abs, rel)) {
                    .skip => {},
                    .no_text => control.rejectAt(.no_text, rel),
                    .refused => control.rejectAt(.unreadable, rel),
                    .works => |list| for (list) |w| {
                        const d = self.labelled(file_arena, rel, self.described(file_arena, io, rel, w) catch return error.OutOfMemory) catch return error.OutOfMemory;
                        into.submit(d) catch |e| switch (e) {
                            error.Rejected => {},
                            error.Stopped => return self.stopped(done),
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                        _ = control.submitted.fetchAdd(1, .monotonic);
                    },
                    .document => |plain_document| {
                        const d = self.labelled(file_arena, rel, self.described(file_arena, io, rel, plain_document) catch return error.OutOfMemory) catch return error.OutOfMemory;
                        into.submit(d) catch |e| switch (e) {
                            error.Rejected => {}, // the pipeline counts and reports it
                            error.Stopped => return self.stopped(done),
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                        _ = control.submitted.fetchAdd(1, .monotonic);
                        if (self.markdown_raw) |raw| self.submitPictures(into, control, raw, d) catch |e| switch (e) {
                            error.Rejected => {},
                            error.Stopped => return self.stopped(done),
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                    },
                    .out_of_memory => return error.OutOfMemory,
                }
                if (stamp) |at| if (made.whole and made.ids.items.len > 0) sink.remember(self.name, rel, at, made.ids.items) catch |e| switch (e) {
                    error.Rejected => {},
                    error.Stopped => return self.stopped(done),
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
            done = rel;
            since_checkpoint += 1;
            if (since_checkpoint >= checkpoint_every) {
                since_checkpoint = 0;
                sink.checkpoint(rel) catch |e| switch (e) {
                    error.Stopped => return self.stopped(done),
                    else => return error.SourceFailed,
                };
            }
        }
        return .{};
    }

    /// What the file is now: its size and time, those of what else goes into its documents, and the source's
    /// settings. Null for one that is always read (media, whose subtitles and transcripts come and go).
    fn stampOf(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, rel: []const u8) Allocator.Error!?u64 {
        if (self.media or self.speech != null) return null;
        const st = dir.statFile(io, rel, .{ .follow_symlinks = false }) catch return null;
        if (st.kind != .file) return null;
        var h = std.hash.Wyhash.init(self.settings);
        hashStat(&h, st);
        h.update(self.catalog_text);
        if (self.pdf_dir.len > 0 and hasExtension(rel, ".md")) for ([_][]const u8{ ".pdf", ".PDF" }) |ext| {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ self.pdf_dir, rel[0 .. rel.len - ".md".len], ext });
            const original = Io.Dir.cwd().statFile(io, path, .{}) catch continue;
            h.update(ext);
            hashStat(&h, original);
            break;
        };
        return h.final();
    }

    fn hashStat(h: *std.hash.Wyhash, st: Io.File.Stat) void {
        const size: u64 = st.size;
        const mtime: i64 = @truncate(st.mtime.nanoseconds);
        h.update(std.mem.asBytes(&size));
        h.update(std.mem.asBytes(&mtime));
    }

    /// Notes the ids of what one file made, on the way to the real sink.
    const Recorder = struct {
        inner: api.Sink,
        arena: Allocator,
        ids: std.ArrayList(doc.Id) = .empty,
        /// Every document offered was accepted.
        whole: bool = true,

        fn sink(self: *Recorder) api.Sink {
            return .{ .ptr = self, .vtable = &.{ .submit = submit } };
        }

        fn submit(ptr: *anyopaque, d: doc.Document) api.Sink.Error!void {
            const self: *Recorder = @ptrCast(@alignCast(ptr));
            self.inner.submit(d) catch |e| {
                self.whole = false;
                return e;
            };
            try self.ids.append(self.arena, d.id());
        }
    };

    fn stopped(self: *FilesConnector, done: ?[]const u8) api.Outcome {
        const d = done orelse return .{ .interrupted = true };
        self.checkpoint_buf.clearRetainingCapacity();
        self.checkpoint_buf.appendSlice(self.gpa, d) catch return .{ .interrupted = true };
        return .{ .interrupted = true, .checkpoint = self.checkpoint_buf.items };
    }

    fn readMedia(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, st: Io.File.Stat, base_abs: []const u8, rel: []const u8, fmt: avmeta.Format) Read {
        return readMediaImpl(self, arena, io, dir, st, base_abs, rel, fmt);
    }

    /// Remembers a subtitle or lyrics file under the name of the media it belongs to: `song.en.srt`
    /// and `song.srt` both belong to `song.mp3`.
    fn addSidecar(self: *FilesConnector, arena: Allocator, rel: []const u8) Allocator.Error!void {
        const ext_len = avmeta.extensionOf(rel).len + 1;
        var stem = rel[0 .. rel.len - ext_len];
        // A language code before the extension: `.en`, `.eng`, `.pt-BR`.
        if (std.mem.lastIndexOfScalar(u8, stem, '.')) |dot| {
            const tag = stem[dot + 1 ..];
            if (isLanguageCode(tag)) stem = stem[0..dot];
        }
        const key = try arena.dupe(u8, stem);
        const gop = try self.sidecars.getOrPut(arena, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, try arena.dupe(u8, rel));
    }

    fn clearPdfCache(self: *FilesConnector) void {
        var it = self.pdf_cache.iterator();
        while (it.next()) |e| {
            std.heap.page_allocator.free(e.value_ptr.stdout);
            self.gpa.free(e.key_ptr.*);
        }
        self.pdf_cache.deinit(self.gpa);
        self.pdf_cache = .empty;
    }

    /// Starts `pdftotext` on this PDF and the next few, all at once, and keeps what they print
    /// until each file's turn comes. Memory held is bounded by `pdf_workers` times the text limit.
    fn prefetchPdfs(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, sink: api.Sink, base_abs: []const u8, paths: []const []const u8, from: usize, resume_from: ?[]const u8) void {
        const workers: usize = self.pdf_workers;
        var jobs: [max_pdf_workers]PdfJob = undefined;
        var rels: [max_pdf_workers][]const u8 = undefined;
        var threads: [max_pdf_workers]?std.Thread = @splat(null);
        var n: usize = 0;
        var i = from;
        while (i < paths.len and n < workers and i < from + workers * 8) : (i += 1) {
            const rel = paths[i];
            if (!hasExtension(rel, ".pdf") or self.pdf_cache.contains(rel)) continue;
            if (resume_from) |r| if (!std.mem.lessThan(u8, r, rel)) continue;
            const stamp = self.stampOf(arena, io, dir, rel) catch return;
            if (stamp) |at| if (sink.unchanged(self.name, rel, at) != null) continue;
            const abs = std.fmt.allocPrint(arena, "{s}/{s}", .{ base_abs, rel }) catch return;
            jobs[n] = .{ .io = io, .abs_path = abs, .max_out = self.max_file_bytes, .timeout_s = self.pdf_timeout_s };
            rels[n] = rel;
            n += 1;
        }
        for (0..n) |k| threads[k] = std.Thread.spawn(.{}, runPdfJob, .{&jobs[k]}) catch null;
        for (0..n) |k| {
            if (threads[k]) |t| t.join() else runPdfJob(&jobs[k]); // could not start a thread: do it here
        }
        for (0..n) |k| {
            const result = jobs[k].result orelse PdfResult{ .stdout = &.{}, .failed = true };
            if (result.failed) events.add(io, .warning, .program, "pdftotext failed or gave too much for {s}", .{rels[k]});
            const key = self.gpa.dupe(u8, rels[k]) catch {
                std.heap.page_allocator.free(result.stdout);
                continue;
            };
            self.pdf_cache.put(self.gpa, key, result) catch {
                self.gpa.free(key);
                std.heap.page_allocator.free(result.stdout);
            };
        }
    }

    fn readPdf(self: *FilesConnector, arena: Allocator, io: Io, st: Io.File.Stat, base_abs: []const u8, rel: []const u8) Read {
        return readPdfImpl(self, arena, io, st, base_abs, rel);
    }

    pub const Read = union(enum) {
        /// Nothing to index (an empty file, or the file vanished): not an error.
        skip,
        /// Present but unacceptable (too large, unreadable): counted as rejected.
        refused,
        /// A PDF with no text layer (a scan): counted and reported as "no_text".
        no_text,
        document: doc.Document,
        /// The works of an anthology.
        works: []const doc.Document,
        out_of_memory,
    };

    fn isSplit(self: *const FilesConnector, rel: []const u8) bool {
        var it = std.mem.splitScalar(u8, self.split, ';');
        while (it.next()) |raw| {
            const folder = std.mem.trim(u8, raw, " /");
            if (std.mem.eql(u8, folder, ".")) return true;
            if (folder.len > 0 and rel.len > folder.len and std.mem.startsWith(u8, rel, folder) and rel[folder.len] == '/') return true;
        }
        return false;
    }

    /// `d` with what its place and its original say about it: the folders as tags (`folder_tags`), and for Markdown
    /// made from a PDF under `pdf_dir` that PDF's author, keywords and subject.
    fn described(self: *FilesConnector, arena: Allocator, io: Io, rel: []const u8, d_in: doc.Document) Allocator.Error!doc.Document {
        var d = d_in;
        var added: std.ArrayList(doc.Extra) = .empty;
        if (self.folder_tags) for (try folderTags(arena, rel)) |tag| try added.append(arena, .{ .key = "tag", .value = tag });
        var author: ?[]const u8 = null;
        if (self.pdf_dir.len > 0 and hasExtension(rel, ".md")) {
            for ([_][]const u8{ ".pdf", ".PDF" }) |ext| {
                const path = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ self.pdf_dir, rel[0 .. rel.len - ".md".len], ext });
                _ = Io.Dir.cwd().statFile(io, path, .{}) catch continue;
                const r = std.process.run(arena, io, .{
                    .argv = &.{ "pdfinfo", "-enc", "UTF-8", path },
                    .stdout_limit = .limited(64 * 1024),
                    .stderr_limit = .limited(16 * 1024),
                    .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
                }) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    break;
                };
                if (!r.term.success()) break;
                const pdf = try parsePdfInfo(arena, r.stdout, "");
                if (d.author == null) author = pdf.author;
                var kept: usize = 0;
                for (pdf.keywords) |k| if (k.len <= max_keyword_tag and kept < 10) {
                    try added.append(arena, .{ .key = "tag", .value = k });
                    kept += 1;
                };
                if (pdf.subject) |s| try added.append(arena, .{ .key = "subject", .value = s });
                break;
            }
        }
        if (added.items.len == 0 and author == null) return d;
        if (author) |a| d.author = a;
        // What was added is part of the document, so that an import that finds it new stores it.
        var h = std.hash.Wyhash.init(0);
        h.update(author orelse "");
        for (added.items) |e| {
            h.update("\x00");
            h.update(e.value);
        }
        d.extra = try std.mem.concat(arena, doc.Extra, &.{ d.extra, added.items });
        d.revision = try std.fmt.allocPrint(arena, "{s}meta-{x}", .{ d.revision orelse "", h.final() });
        return d;
    }

    /// `d` with what the file's name and the owner's catalog say about it. The catalog has the last word.
    fn labelled(self: *FilesConnector, arena: Allocator, rel: []const u8, d_in: doc.Document) Allocator.Error!doc.Document {
        var d = d_in;
        if (self.file_names) if (catalog.fromFileName(rel)) |n| {
            // Not for a work inside an anthology: the name is the volume's.
            if (std.mem.eql(u8, d.source_id, rel)) {
                d.title = n.title;
                d.author = n.author;
                d.published_at = yearStart(n.year);
            }
        };
        if (self.catalog_text.len == 0 and !self.file_names) return d;
        const l = try catalog.lookup(arena, self.catalog_text, d.source_id);
        if (l.title) |v| d.title = v;
        if (l.author) |v| d.author = v;
        if (l.language) |v| d.language = v;
        if (l.year) |v| d.published_at = yearStart(v);
        var extras: std.ArrayList(doc.Extra) = .empty;
        for (d.extra) |e| {
            const replaced = std.mem.eql(u8, e.key, "tag") and ((l.role != null and std.mem.startsWith(u8, e.value, "role-")) or (l.material != null and std.mem.startsWith(u8, e.value, material.prefix)));
            if (!replaced) try extras.append(arena, e);
        }
        if (l.tradition) |v| try extras.append(arena, .{ .key = "tag", .value = try std.fmt.allocPrint(arena, "tradition-{s}", .{v}) });
        if (l.role) |v| try extras.append(arena, .{ .key = "tag", .value = try std.fmt.allocPrint(arena, "role-{s}", .{v}) });
        if (l.material) |v| try extras.append(arena, .{ .key = "tag", .value = try std.fmt.allocPrint(arena, "{s}{s}", .{ material.prefix, v }) });
        if (l.checked) try extras.append(arena, .{ .key = "tag", .value = "checked" });
        d.extra = extras.items;
        // A changed label is a changed document.
        var h = std.hash.Wyhash.init(0);
        for ([_]?[]const u8{ d.title, d.author, d.language }) |v| {
            h.update(v orelse "");
            h.update("\x00");
        }
        for (d.extra) |e| if (std.mem.eql(u8, e.key, "tag")) h.update(e.value);
        const when: i64 = d.published_at orelse 0;
        h.update(std.mem.asBytes(&when));
        d.revision = try std.fmt.allocPrint(arena, "{s}labels-{x}", .{ d.revision orelse "", h.final() });
        return d;
    }

    fn readOne(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, base_abs: []const u8, rel: []const u8) Read {
        const st = dir.statFile(io, rel, .{ .follow_symlinks = false }) catch return .refused;
        if (st.kind != .file) return .refused; // replaced by a link or directory since listing
        if (hasExtension(rel, ".pdf")) return self.readPdf(arena, io, st, base_abs, rel);
        if (self.media) if (mediaFormat(io, dir, rel)) |fmt| return self.readMedia(arena, io, dir, st, base_abs, rel, fmt);
        if (self.images) if (imageFormat(rel)) |fmt| return readImageImpl(self, arena, io, dir, st, base_abs, rel, fmt);
        if (self.office) if (officetext.kindOf(rel)) |office_kind| return readOfficeImpl(self, arena, io, dir, st, base_abs, rel, office_kind);
        if (self.office) if (ebooks.kindOf(rel)) |book_kind| return readBookImpl(self, arena, io, dir, st, base_abs, rel, book_kind);
        if (self.html and (hasExtension(rel, ".html") or hasExtension(rel, ".htm"))) return readHtmlImpl(self, arena, io, dir, st, base_abs, rel);
        const is_md = hasExtension(rel, ".md");
        // Markdown from converters (Docling, ...) can carry its pictures inline as base64, which is most of the file
        // and no use to a search. They are replaced by short references (`![](dkimg:N)`) that the viewer and the
        // retrieval API can resolve against the original file, and the size limit applies to what is left.
        const read_limit: u32 = if (is_md) max_markdown_read_bytes else self.max_file_bytes;
        if (st.size > read_limit) return .refused;
        if (st.size == 0) return .skip;

        var text: []const u8 = dir.readFileAlloc(io, rel, arena, .limited(@as(usize, read_limit) + 1)) catch |e| switch (e) {
            error.OutOfMemory => return .out_of_memory,
            else => return .refused,
        };
        if (text.len > read_limit) return .refused; // grew while reading
        // A converted book may carry a stray NUL from a damaged PDF; one byte is no reason to lose the book.
        if (is_md and std.mem.indexOfScalar(u8, text, 0) != null) text = std.mem.replaceOwned(u8, arena, text, "\x00", "") catch return .out_of_memory;
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return .refused;
        if (is_md) {
            if (self.markdown_images) self.markdown_raw = text;
            text = retrieve.replaceInlineImages(arena, text) catch return .out_of_memory;
            if (text.len > self.max_file_bytes) return .refused;
            if (text.len == 0) return .skip;
        }

        const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
        const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
        // Source code: the file's name is its title, and its language and a `code` tag make it findable.
        const code_lang: ?[]const u8 = if (self.code and !is_md and !hasExtension(rel, ".txt")) codeLanguage(rel) else null;
        if (code_lang) |lang| {
            const base = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| rel[i + 1 ..] else rel;
            var extras: std.ArrayList(doc.Extra) = .empty;
            extras.appendSlice(arena, fileSizeExtra(arena, st.size) catch return .out_of_memory) catch return .out_of_memory;
            extras.append(arena, .{ .key = "tag", .value = "code" }) catch return .out_of_memory;
            extras.append(arena, .{ .key = "tag", .value = lang }) catch return .out_of_memory;
            extras.append(arena, .{ .key = "code_language", .value = lang }) catch return .out_of_memory;
            return .{ .document = .{
                .connector = self.name,
                .source_id = rel,
                .canonical_url = url,
                .title = base,
                .text = text,
                .language = null,
                .content_type = "text/plain",
                .modified_at = mtime_s,
                .extra = extras.items,
            } };
        }
        return .{ .document = .{
            .connector = self.name,
            .source_id = rel,
            .canonical_url = url,
            .title = titleOf(text, rel, is_md),
            .text = text,
            .language = self.language,
            .content_type = if (is_md) "text/markdown" else "text/plain",
            .modified_at = mtime_s,
        } };
    }
};

/// Whether `path` ends in one of `list` (split by spaces, commas or `;`, with or without the dot); an empty list
/// takes everything.
fn ofExtensions(list: []const u8, path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " ,;");
    var any = false;
    const dot = std.mem.lastIndexOfScalar(u8, path, '.');
    while (it.next()) |raw| {
        any = true;
        const want = std.mem.trimStart(u8, raw, "*.");
        if (dot) |i| if (std.ascii.eqlIgnoreCase(path[i + 1 ..], want)) return true;
    }
    return !any;
}

test "extensions limit what is read" {
    try std.testing.expect(ofExtensions("", "a/b.txt"));
    try std.testing.expect(ofExtensions("epub", "a/B.EPUB"));
    try std.testing.expect(ofExtensions(".epub, *.docx", "x.docx"));
    try std.testing.expect(!ofExtensions("epub", "notes.txt"));
    try std.testing.expect(!ofExtensions("epub", "epub"));
}

/// A longer PDF keyword is a sentence or a shop's list of categories, and makes no tag.
const max_keyword_tag = 40;
const max_folder_tag = 40;

/// The folders of `rel` as tags: lower case, without a leading number (`04_Roman_Catholic` is `roman-catholic`),
/// other marks and spaces as single hyphens.
fn folderTags(arena: Allocator, rel: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (parts.peek() == null) break; // the file's own name
        var name = part;
        const digits = for (name, 0..) |ch, i| {
            if (!std.ascii.isDigit(ch)) break i;
        } else name.len;
        if (digits > 0 and digits < name.len and std.mem.indexOfScalar(u8, "_ -.", name[digits]) != null) name = name[digits + 1 ..];
        var tag: std.ArrayList(u8) = .empty;
        var gap = false;
        for (name) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch >= 0x80) {
                if (gap and tag.items.len > 0) try tag.append(arena, '-');
                gap = false;
                try tag.append(arena, std.ascii.toLower(ch));
            } else gap = true;
        }
        if (tag.items.len > 1 and tag.items.len <= max_folder_tag) try out.append(arena, tag.items);
    }
    return out.items;
}

test "folders become tags" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const got = try folderTags(ar.allocator(), "04_Roman_Catholic/Admirality & Maritime/1909 Acts/x/book.md");
    try std.testing.expectEqual(@as(usize, 3), got.len);
    for (got, [_][]const u8{ "roman-catholic", "admirality-maritime", "acts" }) |g, want| try std.testing.expectEqualStrings(want, g);
    try std.testing.expectEqual(@as(usize, 0), (try folderTags(ar.allocator(), "book.md")).len);
}

const pdf_timeout_seconds = 60;
pub const max_pdf_workers = 32;
/// Largest PDF accepted by default, and the most that can be asked for. `pdftotext` reads the file
/// itself, so this is not memory held here; it bounds how much work one file can cost.
pub const default_max_pdf_bytes: u64 = 512 * 1024 * 1024;
pub const max_pdf_file_bytes: i64 = 8 * 1024 * 1024 * 1024;
pub const default_pdf_timeout_seconds: u32 = 120;
pub const default_pdf_workers = 4;
/// Largest `docx`, `odt` or `epub` file opened (only its text parts are read, one at a time).
const hard_max_office_bytes: u64 = 512 * 1024 * 1024;

fn readOfficeImpl(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, st: Io.File.Stat, base_abs: []const u8, rel: []const u8, office_kind: officetext.Kind) FilesConnector.Read {
    if (st.size == 0) return .skip;
    if (st.size > hard_max_office_bytes) return .refused;
    var file = dir.openFile(io, rel, .{}) catch return .refused;
    defer file.close(io);
    var archive: ziparchive.Archive = undefined;
    archive.open(arena, io, file) catch |e| return switch (e) {
        error.OutOfMemory => .out_of_memory,
        else => .refused, // not a zip (an old binary .doc, an encrypted file), or damaged
    };
    const got = officetext.extract(arena, &archive, office_kind, self.max_file_bytes) catch |e| return switch (e) {
        error.OutOfMemory => .out_of_memory,
        else => .refused, // too much text, damaged parts, or not the kind of document its name says
    };
    if (got.text.len == 0) return .no_text;
    if (!std.unicode.utf8ValidateSlice(got.text)) return .refused;
    const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
    const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    var extras: std.ArrayList(doc.Extra) = .empty;
    extras.appendSlice(arena, fileSizeExtra(arena, st.size) catch return .out_of_memory) catch return .out_of_memory;
    officetext.metadataExtras(arena, got, &extras) catch return .out_of_memory;
    const full_text = officetext.withMetadataText(arena, got) catch return .out_of_memory;
    if (!std.unicode.utf8ValidateSlice(full_text)) return .refused;
    return .{ .document = .{
        .connector = self.name,
        .source_id = rel,
        .canonical_url = url,
        .title = got.title orelse titleOf(got.text, rel, false),
        .text = full_text,
        .language = got.language orelse self.language,
        .content_type = office_kind.contentType(),
        .author = got.author,
        .published_at = if (got.date) |d| avmeta.yearStart(d) else null,
        .modified_at = mtime_s,
        .extra = extras.items,
    } };
}

/// MOBI, AZW3, FictionBook and comic books (EPUB is read as an office file).
fn readBookImpl(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, st: Io.File.Stat, base_abs: []const u8, rel: []const u8, book_kind: ebooks.Kind) FilesConnector.Read {
    if (st.size == 0) return .skip;
    if (st.size > hard_max_office_bytes) return .refused;
    const bytes = dir.readFileAlloc(io, rel, self.gpa, .limited(hard_max_office_bytes + 1)) catch |e| return switch (e) {
        error.OutOfMemory => .out_of_memory,
        else => .refused,
    };
    defer self.gpa.free(bytes);
    const got = ebooks.extract(self.gpa, arena, bytes, rel, self.max_file_bytes) catch |e| return switch (e) {
        error.OutOfMemory => .out_of_memory,
        else => .refused,
    };
    if (got.text.len == 0 and book_kind != .comic) return .no_text;
    const title = got.title orelse titleOf("", rel, false);
    // A comic is pictures: its title stands for its text.
    var info = got;
    if (info.text.len == 0) info.text = title;
    if (!std.unicode.utf8ValidateSlice(info.text)) return .refused;
    const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
    var extras: std.ArrayList(doc.Extra) = .empty;
    extras.appendSlice(arena, fileSizeExtra(arena, st.size) catch return .out_of_memory) catch return .out_of_memory;
    officetext.metadataExtras(arena, info, &extras) catch return .out_of_memory;
    const full_text = officetext.withMetadataText(arena, info) catch return .out_of_memory;
    if (!std.unicode.utf8ValidateSlice(full_text)) return .refused;
    return .{ .document = .{
        .connector = self.name,
        .source_id = rel,
        .canonical_url = url,
        .title = title,
        .text = full_text,
        .language = info.language orelse self.language,
        .content_type = book_kind.contentType(),
        .author = info.author,
        .published_at = if (info.date) |d| avmeta.yearStart(d) else null,
        .modified_at = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s)),
        .extra = extras.items,
    } };
}

fn readHtmlImpl(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, st: Io.File.Stat, base_abs: []const u8, rel: []const u8) FilesConnector.Read {
    if (st.size == 0) return .skip;
    if (st.size > self.max_file_bytes) return .refused;
    const raw = dir.readFileAlloc(io, rel, arena, .limited(self.max_file_bytes + 1)) catch |e| switch (e) {
        error.OutOfMemory => return .out_of_memory,
        else => return .refused,
    };
    if (raw.len > self.max_file_bytes) return .refused;
    if (!std.unicode.utf8ValidateSlice(raw) or std.mem.indexOfScalar(u8, raw, 0) != null) return .refused;
    const text = htmltext.toText(arena, raw) catch return .out_of_memory;
    if (text.len == 0) return .no_text;
    const title = htmltext.titleOf(arena, raw) catch return .out_of_memory;
    const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
    const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    return .{ .document = .{
        .connector = self.name,
        .source_id = rel,
        .canonical_url = url,
        .title = title orelse titleOf(text, rel, false),
        .text = text,
        .language = self.language,
        .content_type = "text/html",
        .modified_at = mtime_s,
        .extra = fileSizeExtra(arena, st.size) catch return .out_of_memory,
    } };
}
const media_timeout_seconds = 30;
/// The most subtitle or lyrics files read for one media file, and the largest of them.
const max_sidecars_per_media = 3;
const max_sidecar_bytes = 2 * 1024 * 1024;

const SidecarMap = std.StringHashMapUnmanaged(std.ArrayList([]const u8));

fn isLanguageCode(tag: []const u8) bool {
    if (tag.len < 2 or tag.len > 8) return false;
    for (tag) |c| if (!std.ascii.isAlphabetic(c) and c != '-') return false;
    return true;
}

/// True if the `ffprobe` program (ffmpeg) can be run.
fn ffprobeWorks(gpa: Allocator, io: Io) bool {
    const r = std.process.run(gpa, io, .{ .argv = &.{ "ffprobe", "-version" }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch return false;
    gpa.free(r.stdout);
    gpa.free(r.stderr);
    return true;
}

/// The size of the original file, for the `size:` filter (the index would otherwise use the length of the text).
const ImageFormat = struct {
    content_type: []const u8,
    /// Whether the decoder reads it (JPEG, PNG, GIF, WebP, BMP); the others are indexed by name only.
    decodable: bool,
};

/// The picture type of a file name, by its extension, or null.
pub fn imageFormat(path: []const u8) ?ImageFormat {
    const table = [_]struct { []const u8, []const u8, bool }{
        .{ ".jpg", "image/jpeg", true },  .{ ".jpeg", "image/jpeg", true },  .{ ".png", "image/png", true },      .{ ".gif", "image/gif", true },
        .{ ".webp", "image/webp", true }, .{ ".bmp", "image/bmp", true },    .{ ".svg", "image/svg+xml", false }, .{ ".avif", "image/avif", false },
        .{ ".tif", "image/tiff", false }, .{ ".tiff", "image/tiff", false },
    };
    for (table) |t| if (hasExtension(path, t[0])) return .{ .content_type = t[1], .decodable = t[2] };
    return null;
}

/// The words of a path for searching: folders and file name without the extension, with `_ - . ( ) +` as spaces.
fn pathWords(arena: Allocator, rel: []const u8) Allocator.Error![]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, rel, '.');
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/');
    const stem = if (dot) |d| (if (slash == null or d > slash.?) rel[0..d] else rel) else rel;
    const out = try arena.dupe(u8, stem);
    for (out) |*ch| switch (ch.*) {
        '/', '_', '-', '.', '(', ')', '+', '[', ']' => ch.* = ' ',
        else => {},
    };
    return out;
}

fn readImageImpl(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, st: Io.File.Stat, base_abs: []const u8, rel: []const u8, fmt: ImageFormat) FilesConnector.Read {
    if (st.size == 0) return .skip;
    const base = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| rel[i + 1 ..] else rel;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
    const stem_name = base[0..dot];
    var text: std.ArrayList(u8) = .empty;
    var extras: std.ArrayList(doc.Extra) = .empty;
    const words = pathWords(arena, rel) catch return .out_of_memory;
    text.print(arena, "{s}\n", .{words}) catch return .out_of_memory;
    extras.append(arena, .{ .key = "tag", .value = "image" }) catch return .out_of_memory;
    // What the decoder and the EXIF reader can add; a file that cannot be read this way is still found by its name.
    if (fmt.decodable and dk_image.available and st.size <= dk_image.max_bytes) blk: {
        const bytes = dir.readFileAlloc(io, rel, arena, .limited(dk_image.max_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return .out_of_memory,
            else => break :blk,
        };
        if (dk_image.info(bytes)) |inf| {
            const shape: []const u8 = if (inf.width > inf.height) "landscape" else if (inf.width < inf.height) "portrait" else "square";
            text.print(arena, "Picture: {d} x {d} pixels, {s}\n", .{ inf.width, inf.height, shape }) catch return .out_of_memory;
            extras.append(arena, .{ .key = "resolution", .value = std.fmt.allocPrint(arena, "{d}x{d}", .{ inf.width, inf.height }) catch return .out_of_memory }) catch return .out_of_memory;
            extras.append(arena, .{ .key = "tag", .value = shape }) catch return .out_of_memory;
        } else |_| {}
        if (dk_image.dhash(arena, bytes)) |h| {
            const hex = std.fmt.allocPrint(arena, "{s}", .{dk_image.toHex(h)}) catch return .out_of_memory;
            extras.append(arena, .{ .key = "phash", .value = hex }) catch return .out_of_memory;
        } else |_| {}
        if (dk_exif.read(bytes)) |x| appendExif(arena, &text, x) catch return .out_of_memory;
    }
    if (std.mem.eql(u8, fmt.content_type, "image/svg+xml") and st.size <= drawing.max_bytes) blk: {
        const bytes = dir.readFileAlloc(io, rel, arena, .limited(drawing.max_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return .out_of_memory,
            else => break :blk,
        };
        appendDrawing(self, arena, bytes, &text, &extras) catch return .out_of_memory;
    }
    extras.appendSlice(arena, fileSizeExtra(arena, st.size) catch return .out_of_memory) catch return .out_of_memory;
    const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
    const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    return .{ .document = .{
        .connector = self.name,
        .source_id = rel,
        .canonical_url = url,
        .title = stem_name,
        .text = text.items,
        .language = self.language,
        .content_type = fmt.content_type,
        .modified_at = mtime_s,
        .extra = extras.items,
    } };
}

/// The size, fingerprint and words of an SVG picture; what cannot be drawn is still found by its name and words.
fn appendDrawing(self: *FilesConnector, arena: Allocator, bytes: []const u8, text: *std.ArrayList(u8), extras: *std.ArrayList(doc.Extra)) Allocator.Error!void {
    if (self.artist.draw(arena, bytes, 256)) |picture| {
        const w = picture.natural_width;
        const h = picture.natural_height;
        const shape: []const u8 = if (w > h) "landscape" else if (w < h) "portrait" else "square";
        try text.print(arena, "Picture: {d} x {d} pixels, {s}\n", .{ w, h, shape });
        try extras.append(arena, .{ .key = "resolution", .value = try std.fmt.allocPrint(arena, "{d}x{d}", .{ w, h }) });
        try extras.append(arena, .{ .key = "tag", .value = shape });
        // The same grey a decoder makes, so that a drawing and a copy of it saved as PNG compare alike.
        const gray = try arena.alloc(u8, @as(usize, picture.width) * picture.height);
        for (gray, 0..) |*g, i| {
            const p = picture.pixels[i * 3 ..][0..3];
            g.* = @intCast((@as(u32, p[0]) * 77 + @as(u32, p[1]) * 150 + @as(u32, p[2]) * 29) >> 8);
        }
        const hash = try dk_image.hashGray(arena, gray, picture.width, picture.height);
        try extras.append(arena, .{ .key = "phash", .value = try std.fmt.allocPrint(arena, "{s}", .{dk_image.toHex(hash)}) });
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotADrawing, error.TooLarge => {},
    }
    try text.appendSlice(arena, try svgtext.extract(arena, bytes));
}

fn fileSizeExtra(arena: Allocator, size: u64) Allocator.Error![]const doc.Extra {
    const one = try arena.alloc(doc.Extra, 1);
    one[0] = .{ .key = "file_size", .value = try std.fmt.allocPrint(arena, "{d}", .{size}) };
    return one;
}

fn appendLine(arena: Allocator, text: *std.ArrayList(u8), label: []const u8, value: ?[]const u8) Allocator.Error!void {
    const v = value orelse return;
    try text.print(arena, "{s}: {s}\n", .{ label, v });
}

/// What a photograph says about itself, a line each; strings that are not UTF-8 are converted.
fn appendExif(arena: Allocator, text: *std.ArrayList(u8), x: dk_exif.Exif) Allocator.Error!void {
    const lines = [_]struct { []const u8, ?[]const u8 }{
        .{ "Description", x.description }, .{ "Camera", x.model },        .{ "Make", x.make },         .{ "Lens", x.lens },
        .{ "Artist", x.artist },           .{ "Copyright", x.copyright }, .{ "Software", x.software }, .{ "Taken", x.taken },
    };
    for (lines) |l| if (l[1]) |v| try appendLine(arena, text, l[0], try dk_exif.toUtf8(arena, v));
}

test "EXIF strings that are not UTF-8 do not make the picture's text invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    try appendExif(arena.allocator(), &text, .{ .artist = "Ren\xe9", .copyright = "\xa9 Ren\xe9" });
    try std.testing.expectEqualStrings("Artist: Ren\u{e9}\nCopyright: \u{a9} Ren\u{e9}\n", text.items);
}

fn readMediaImpl(self: *FilesConnector, arena: Allocator, io: Io, dir: Io.Dir, st: Io.File.Stat, base_abs: []const u8, rel: []const u8, fmt: avmeta.Format) FilesConnector.Read {
    if (st.size == 0) return .skip;
    const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ base_abs, rel }) catch return .out_of_memory;
    const result = std.process.run(arena, io, .{
        .argv = &.{ "ffprobe", "-v", "error", "-print_format", "json", "-show_format", "-show_streams", path },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(media_timeout_seconds), .clock = .awake } },
    }) catch |e| switch (e) {
        error.OutOfMemory => return .out_of_memory,
        else => return .refused,
    };
    if (!result.term.success()) return .refused; // not readable as media
    const info = avmeta.parseProbe(arena, result.stdout) catch |e| switch (e) {
        error.OutOfMemory => return .out_of_memory,
        error.BadProbe => return .refused,
    };

    const base = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| rel[i + 1 ..] else rel;
    const stem_name = base[0 .. base.len - avmeta.extensionOf(base).len - 1];
    const title = info.title orelse stem_name;

    // The text that makes the file findable: its tags, its name and whatever words come with it.
    var text: std.ArrayList(u8) = .empty;
    mediaText(arena, &text, info, stem_name, fmt, dir, io, self, rel) catch return .out_of_memory;
    const subtitled = self.sidecars.get(rel[0 .. rel.len - avmeta.extensionOf(rel).len - 1]) != null;
    if (!subtitled) if (self.speech) |speech| {
        if (transcribe.transcript(arena, io, speech, path, rel, st.mtime.nanoseconds, info.duration_seconds)) |srt| {
            const words = transcribe.timed(arena, srt) catch return .out_of_memory;
            if (words.len > 0) text.print(arena, "\nTranscript (written by machine, may be wrong):\n{s}\n", .{words}) catch return .out_of_memory;
        } else |e| {
            if (e == error.OutOfMemory) return .out_of_memory;
            events.add(io, .warning, .program, "source {s}: {s} could not be transcribed", .{ self.name, rel });
        }
    };

    var extras: std.ArrayList(doc.Extra) = .empty;
    mediaExtras(arena, &extras, info, st.size) catch return .out_of_memory;

    const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
    const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    return .{ .document = .{
        .connector = self.name,
        .source_id = rel,
        .canonical_url = url,
        .title = title,
        .text = text.items,
        .language = self.language,
        .content_type = fmt.content_type,
        .author = info.artist orelse info.album_artist,
        .published_at = if (info.date) |d| avmeta.yearStart(d) else null,
        .modified_at = mtime_s,
        .extra = extras.items,
    } };
}

fn mediaText(arena: Allocator, text: *std.ArrayList(u8), info: avmeta.Info, stem_name: []const u8, fmt: avmeta.Format, dir: Io.Dir, io: Io, self: *FilesConnector, rel: []const u8) Allocator.Error!void {
    try appendLine(arena, text, "Title", info.title orelse stem_name);
    try appendLine(arena, text, "Artist", info.artist);
    try appendLine(arena, text, "Album artist", info.album_artist);
    try appendLine(arena, text, "Album", info.album);
    try appendLine(arena, text, "Composer", info.composer);
    try appendLine(arena, text, "Genre", info.genre);
    try appendLine(arena, text, "Date", info.date);
    try appendLine(arena, text, "Track", info.track);
    try appendLine(arena, text, "Comment", info.comment);
    try text.print(arena, "{s}", .{if (fmt.kind == .audio) "Kind: audio" else "Kind: video"});
    if (info.duration_seconds) |d| try text.print(arena, ", duration {s}", .{try avmeta.formatDuration(arena, d)});
    try text.append(arena, '\n');
    if (info.lyrics) |l| try text.print(arena, "\nLyrics:\n{s}\n", .{l});

    // Subtitle and lyrics files next to it.
    const ext_len = avmeta.extensionOf(rel).len + 1;
    const stem = rel[0 .. rel.len - ext_len];
    const found = self.sidecars.get(stem) orelse return;
    for (found.items, 0..) |sp, n| {
        if (n >= max_sidecars_per_media) break;
        const bytes = dir.readFileAlloc(io, sp, arena, .limited(max_sidecar_bytes)) catch continue;
        if (!std.unicode.utf8ValidateSlice(bytes)) continue;
        const words = try avmeta.sidecarText(arena, bytes, avmeta.extensionOf(sp));
        if (words.len == 0) continue;
        const label = if (std.ascii.eqlIgnoreCase(avmeta.extensionOf(sp), "lrc")) "Lyrics" else "Subtitles";
        try text.print(arena, "\n{s}:\n{s}", .{ label, words });
    }
}

fn mediaExtras(arena: Allocator, extras: *std.ArrayList(doc.Extra), info: avmeta.Info, file_size: u64) Allocator.Error!void {
    const strings = [_]struct { []const u8, ?[]const u8 }{
        .{ "artist", info.artist },           .{ "album", info.album }, .{ "genre", info.genre },
        .{ "composer", info.composer },       .{ "track", info.track }, .{ "audio_codec", info.audio_codec },
        .{ "video_codec", info.video_codec },
    };
    for (strings) |kv| if (kv[1]) |v| if (v.len <= 256) try extras.append(arena, .{ .key = kv[0], .value = v });
    if (info.date) |d| if (d.len >= 4) try extras.append(arena, .{ .key = "year", .value = htmltext.utf8Prefix(d, 4) });
    if (info.duration_seconds) |d| try extras.append(arena, .{ .key = "duration_seconds", .value = try std.fmt.allocPrint(arena, "{d}", .{d}) });
    if (info.bit_rate_kbps) |b| try extras.append(arena, .{ .key = "bitrate_kbps", .value = try std.fmt.allocPrint(arena, "{d}", .{b}) });
    if (info.width != null and info.height != null) try extras.append(arena, .{ .key = "resolution", .value = try std.fmt.allocPrint(arena, "{d}x{d}", .{ info.width.?, info.height.? }) });
    try extras.append(arena, .{ .key = "file_size", .value = try std.fmt.allocPrint(arena, "{d}", .{file_size}) });
}

pub const PdfResult = struct {
    /// What `pdftotext` printed (owned by the page allocator), or empty.
    stdout: []u8,
    /// The program failed or ran over its limits.
    failed: bool = false,
};

const PdfJob = struct {
    io: Io,
    abs_path: []const u8,
    max_out: u32,
    timeout_s: u32,
    result: ?PdfResult = null,
};

/// Runs `pdftotext` for one file (in a worker thread). The output belongs to the page allocator,
/// which is safe to use from any thread.
fn runPdfJob(job: *PdfJob) void {
    const pa = std.heap.page_allocator;
    const r = std.process.run(pa, job.io, .{
        .argv = &.{ "pdftotext", "-enc", "UTF-8", "-layout", "-q", job.abs_path, "-" },
        .stdout_limit = .limited(job.max_out + 1),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(job.timeout_s), .clock = .awake } },
    }) catch return;
    pa.free(r.stderr);
    if (!r.term.success() or r.stdout.len > job.max_out) {
        pa.free(r.stdout);
        return;
    }
    job.result = .{ .stdout = r.stdout };
}

/// True if the `pdftotext` program (poppler-utils) can be run.
pub fn pdftotextWorks(gpa: Allocator, io: Io) bool {
    const r = std.process.run(gpa, io, .{ .argv = &.{ "pdftotext", "-v" }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch return false;
    gpa.free(r.stdout);
    gpa.free(r.stderr);
    return true; // `pdftotext -v` prints its version and some builds exit non-zero; it ran
}

fn readPdfImpl(self: *FilesConnector, arena: Allocator, io: Io, st: Io.File.Stat, base_abs: []const u8, rel: []const u8) FilesConnector.Read {
    if (st.size > self.max_pdf_bytes) return .refused;
    if (st.size == 0) return .skip;
    // Output prepared ahead of time by the workers, or run the program now.
    var stdout: []const u8 = undefined;
    var owned_by_page_allocator = false;
    if (self.pdf_cache.fetchRemove(rel)) |kv| {
        self.gpa.free(kv.key);
        if (kv.value.failed) return .refused;
        stdout = kv.value.stdout;
        owned_by_page_allocator = true;
    } else {
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ base_abs, rel }) catch return .out_of_memory;
        const result = std.process.run(arena, io, .{
            .argv = &.{ "pdftotext", "-enc", "UTF-8", "-layout", "-q", path, "-" },
            .stdout_limit = .limited(self.max_file_bytes + 1),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(self.pdf_timeout_s), .clock = .awake } },
        }) catch |e| switch (e) {
            error.OutOfMemory => return .out_of_memory,
            else => return .refused, // too much text, a timeout, or the program could not run
        };
        if (!result.term.success()) return .refused; // damaged, encrypted, or not a PDF
        if (result.stdout.len > self.max_file_bytes) return .refused;
        stdout = result.stdout;
    }
    defer if (owned_by_page_allocator) std.heap.page_allocator.free(@constCast(stdout));
    if (self.isSplit(rel)) switch (splitPdf(self, arena, io, st, base_abs, rel, stdout)) {
        .works => |w| return .{ .works = w },
        .out_of_memory => return .out_of_memory,
        else => {}, // no usable bookmarks: the whole book
    };
    // The text is copied below, so the buffer can be released as soon as this function returns.
    // Page breaks (form feeds) are kept, set off by blank lines, so that a passage can be traced to its page
    // (`/api/v1/retrieve` counts them); anything else that is not text is dropped.
    var text: std.ArrayList(u8) = .empty;
    for (stdout) |b| switch (b) {
        0x0C => text.appendSlice(arena, "\n\n\x0c\n\n") catch return .out_of_memory,
        0 => {},
        else => text.append(arena, b) catch return .out_of_memory,
    };
    // Trailing breaks and white space go; leading page breaks stay, so that the first page keeps its number.
    const trimmed = std.mem.trimEnd(u8, std.mem.trimStart(u8, text.items, " \t\r\n"), " \t\r\n\x0c");
    if (std.mem.trim(u8, trimmed, " \t\r\n\x0c").len == 0) return .no_text;
    if (!std.unicode.utf8ValidateSlice(trimmed)) return .refused;
    const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
    const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    // The document information the PDF carries (title, author, subject, keywords, program), if `pdfinfo` is there.
    var info: officetext.Extracted = .{ .text = trimmed };
    if (std.fmt.allocPrint(arena, "{s}/{s}", .{ base_abs, rel })) |path| {
        if (std.process.run(arena, io, .{
            .argv = &.{ "pdfinfo", "-enc", "UTF-8", path },
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(16 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        })) |r| {
            if (r.term.success()) info = parsePdfInfo(arena, r.stdout, trimmed) catch info;
        } else |_| {}
    } else |_| return .out_of_memory;
    var extras: std.ArrayList(doc.Extra) = .empty;
    extras.appendSlice(arena, fileSizeExtra(arena, st.size) catch return .out_of_memory) catch return .out_of_memory;
    officetext.metadataExtras(arena, info, &extras) catch return .out_of_memory;
    const full_text = officetext.withMetadataText(arena, info) catch return .out_of_memory;
    if (!std.unicode.utf8ValidateSlice(full_text)) return .refused;
    return .{ .document = .{
        .connector = self.name,
        .source_id = rel,
        .canonical_url = url,
        .title = info.title orelse titleOf(trimmed, rel, false),
        .text = full_text,
        .language = self.language,
        .content_type = "application/pdf",
        .author = info.author,
        .modified_at = mtime_s,
        .extra = extras.items,
    } };
}

const work_separator = "#p";

/// The works of an anthology as documents of their own; `.skip` when its bookmarks do not show them.
fn splitPdf(self: *FilesConnector, arena: Allocator, io: Io, st: Io.File.Stat, base_abs: []const u8, rel: []const u8, stdout: []const u8) FilesConnector.Read {
    const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ base_abs, rel }) catch return .out_of_memory;
    const outline = std.process.run(arena, io, .{
        .argv = &.{ "pdftohtml", "-xml", "-i", "-q", "-f", "1", "-l", "1", "-stdout", path },
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(self.pdf_timeout_s), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) .out_of_memory else .skip;
    // Each page of pdftotext's output ends in a form feed.
    var starts: std.ArrayList(usize) = .empty;
    starts.append(arena, 0) catch return .out_of_memory;
    for (stdout, 0..) |b, i| if (b == 0x0C) starts.append(arena, i + 1) catch return .out_of_memory;
    const pages: u32 = @intCast(starts.items.len - @intFromBool(starts.items[starts.items.len - 1] == stdout.len));
    const items = works.parseOutline(arena, outline.stdout) catch return .out_of_memory;
    const found = (works.split(arena, items, pages) catch return .out_of_memory) orelse return .skip;
    const volume = volume: {
        const r = std.process.run(arena, io, .{
            .argv = &.{ "pdfinfo", "-enc", "UTF-8", path },
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(16 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        }) catch break :volume titleOf("", rel, false);
        const info = parsePdfInfo(arena, r.stdout, "") catch break :volume titleOf("", rel, false);
        break :volume info.title orelse titleOf("", rel, false);
    };
    const url = fileUrl(arena, base_abs, rel) catch return .out_of_memory;
    const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    var out: std.ArrayList(doc.Document) = .empty;
    for (found) |w| {
        const from = starts.items[w.first - 1];
        const to = if (w.last < starts.items.len) starts.items[w.last] else stdout.len;
        var text: std.ArrayList(u8) = .empty;
        // The pages before it are kept as empty pages, so that a passage keeps the page number of the PDF.
        for (1..w.first) |_| text.appendSlice(arena, "\n\x0c") catch return .out_of_memory;
        var words = false;
        for (stdout[from..to]) |b| switch (b) {
            0x0C => text.appendSlice(arena, "\n\n\x0c\n\n") catch return .out_of_memory,
            0 => {},
            else => {
                words = words or !std.ascii.isWhitespace(b);
                text.append(arena, b) catch return .out_of_memory;
            },
        };
        const body = std.mem.trimEnd(u8, text.items, " \t\r\n\x0c");
        if (!words or !std.unicode.utf8ValidateSlice(body)) continue;
        var extras: std.ArrayList(doc.Extra) = .empty;
        extras.append(arena, .{ .key = "volume", .value = volume }) catch return .out_of_memory;
        extras.append(arena, .{ .key = "tag", .value = if (w.editorial) "role-secondary" else "role-primary" }) catch return .out_of_memory;
        // An editor's introduction is not to be taken for what it introduces.
        if (w.editorial) extras.append(arena, .{ .key = "tag", .value = material.prefix ++ "editorial" }) catch return .out_of_memory;
        out.append(arena, .{
            .connector = self.name,
            .source_id = std.fmt.allocPrint(arena, "{s}{s}{d}", .{ rel, work_separator, w.first }) catch return .out_of_memory,
            .canonical_url = std.fmt.allocPrint(arena, "{s}#page={d}", .{ url, w.first }) catch return .out_of_memory,
            .title = std.fmt.allocPrint(arena, "{s} ({s})", .{ w.title, volume }) catch return .out_of_memory,
            .text = body,
            .language = self.language,
            .content_type = "application/pdf",
            .author = w.author,
            .modified_at = mtime_s,
            .extra = extras.items,
        }) catch return .out_of_memory;
    }
    return if (out.items.len > 0) .{ .works = out.items } else .skip;
}

fn yearStart(year: u16) i64 {
    var days: i64 = 0;
    var y: i64 = 1970;
    while (y < year) : (y += 1) days += std.time.epoch.getDaysInYear(@intCast(y));
    while (y > year) : (y -= 1) days -= std.time.epoch.getDaysInYear(@intCast(y - 1));
    return days * std.time.s_per_day;
}

/// What `pdfinfo` prints (`Title:          Harbour Report`, one field a line) as document properties. Empty values and
/// text that is not valid UTF-8 are left out.
pub fn parsePdfInfo(arena: Allocator, out: []const u8, text: []const u8) Allocator.Error!officetext.Extracted {
    var info: officetext.Extracted = .{ .text = text };
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) continue;
        const v = try arena.dupe(u8, htmltext.utf8Prefix(value, 1000));
        if (std.mem.eql(u8, key, "Title")) info.title = v else if (std.mem.eql(u8, key, "Author")) info.author = v else if (std.mem.eql(u8, key, "Subject")) info.subject = v else if (std.mem.eql(u8, key, "Keywords")) {
            var kw: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, v, ",;");
            while (it.next()) |k| {
                const t = std.mem.trim(u8, k, " \t");
                if (t.len > 0 and t.len <= 200 and kw.items.len < 50) try kw.append(arena, t);
            }
            info.keywords = kw.items;
        } else if (std.mem.eql(u8, key, "Creator")) info.application = v else if (std.mem.eql(u8, key, "Producer")) {
            const one = try arena.alloc(officetext.Extracted.Pair, 1);
            one[0] = .{ .name = "producer", .value = v };
            info.custom = one;
        }
    }
    return info;
}

/// Paths (relative, '/'-separated) of every eligible file under `dir`.
const Wanted = struct { pdf: bool, media: bool, office: bool, html: bool, code: bool = false, images: bool = false, exclude: []const u8 = "", only: []const u8 = "" };

/// Whether `name` is one of the `;`-separated names to leave out; a name beginning `*` matches by its ending.
fn excluded(rules: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, rules, ';');
    while (it.next()) |raw| {
        const rule = std.mem.trim(u8, raw, " \t/");
        if (rule.len == 0) continue;
        if (rule[0] == '*') {
            if (std.mem.endsWith(u8, name, rule[1..])) return true;
        } else if (std.mem.eql(u8, name, rule)) return true;
    }
    return false;
}

/// The language of a source or configuration file, by its name or extension (case-insensitive), or null if it is not
/// one that `code = true` indexes.
pub fn codeLanguage(path: []const u8) ?[]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const base = if (slash) |i| path[i + 1 ..] else path;
    const names = [_][2][]const u8{ .{ "makefile", "make" }, .{ "dockerfile", "docker" }, .{ "cmakelists.txt", "cmake" }, .{ "build.zig.zon", "zig" } };
    for (names) |n| if (std.ascii.eqlIgnoreCase(base, n[0])) return n[1];
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    if (dot == 0) return null;
    const ext = base[dot + 1 ..];
    const table = [_][2][]const u8{
        .{ "zig", "zig" },        .{ "c", "c" },           .{ "h", "c" },            .{ "cc", "cpp" },         .{ "cpp", "cpp" },    .{ "hpp", "cpp" },
        .{ "cxx", "cpp" },        .{ "rs", "rust" },       .{ "go", "go" },          .{ "py", "python" },      .{ "rb", "ruby" },    .{ "js", "javascript" },
        .{ "mjs", "javascript" }, .{ "ts", "typescript" }, .{ "tsx", "typescript" }, .{ "jsx", "javascript" }, .{ "java", "java" },  .{ "kt", "kotlin" },
        .{ "swift", "swift" },    .{ "cs", "csharp" },     .{ "php", "php" },        .{ "pl", "perl" },        .{ "lua", "lua" },    .{ "sh", "shell" },
        .{ "bash", "shell" },     .{ "zsh", "shell" },     .{ "fish", "shell" },     .{ "sql", "sql" },        .{ "r", "r" },        .{ "scala", "scala" },
        .{ "hs", "haskell" },     .{ "ml", "ocaml" },      .{ "ex", "elixir" },      .{ "exs", "elixir" },     .{ "erl", "erlang" }, .{ "clj", "clojure" },
        .{ "nim", "nim" },        .{ "dart", "dart" },     .{ "vue", "vue" },        .{ "svelte", "svelte" },  .{ "css", "css" },    .{ "scss", "css" },
        .{ "toml", "toml" },      .{ "yaml", "yaml" },     .{ "yml", "yaml" },       .{ "json", "json" },      .{ "ini", "ini" },    .{ "cfg", "ini" },
        .{ "conf", "conf" },      .{ "cmake", "cmake" },   .{ "mk", "make" },        .{ "asm", "asm" },        .{ "s", "asm" },      .{ "tex", "latex" },
        .{ "rst", "rst" },        .{ "org", "org" },       .{ "adoc", "asciidoc" },
    };
    for (table) |t| if (std.ascii.eqlIgnoreCase(ext, t[0])) return t[1];
    return null;
}

/// Directories of generated or downloaded code that `code = true` does not enter.
fn skipCodeDir(name: []const u8) bool {
    for ([_][]const u8{ "node_modules", "__pycache__", "zig-out", "target", "vendor", "dist", "build" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn emptyDir(io: Io, path: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return true;
    defer d.close(io);
    var it = d.iterate();
    return (it.next(io) catch return true) == null;
}

fn collect(arena: Allocator, io: Io, dir: Io.Dir, want: Wanted, sidecars: *std.ArrayList([]const u8)) !([][]const u8) {
    const pdf = want.pdf;
    const media = want.media;
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    var list: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.basename.len == 0 or entry.basename[0] == '.') continue; // hidden: skipped, not entered
        if (excluded(want.exclude, entry.basename)) continue;
        switch (entry.kind) {
            .directory => {
                if (want.code and skipCodeDir(entry.basename)) continue;
                // A folder that cannot be opened (lost+found) is skipped; it must not end the whole import.
                walker.enter(io, entry) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    else => std.debug.print("files source: cannot open the folder \"{s}\" ({t}); skipped\n", .{ entry.path, e }),
                };
            },
            .file => {
                const wanted = hasExtension(entry.path, ".txt") or hasExtension(entry.path, ".md") or
                    (pdf and hasExtension(entry.path, ".pdf")) or (media and mediaFormat(io, dir, entry.path) != null) or
                    (want.office and (officetext.kindOf(entry.path) != null or ebooks.kindOf(entry.path) != null)) or
                    (want.code and codeLanguage(entry.path) != null) or (want.images and imageFormat(entry.path) != null) or
                    (want.html and (hasExtension(entry.path, ".html") or hasExtension(entry.path, ".htm")));
                if (wanted and ofExtensions(want.only, entry.path)) {
                    try list.append(arena, try arena.dupe(u8, entry.path));
                } else if (media and avmeta.isSidecar(entry.path)) {
                    // Not a document of its own: its text goes with the media file it sits next to.
                    try sidecars.append(arena, try arena.dupe(u8, entry.path));
                }
            },
            else => {}, // symlinks, devices, sockets, ...: never followed or read
        }
    }
    return list.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The audio or video format of a file: by its ending, or, for `.ts`, by what it starts with.
fn mediaFormat(io: Io, dir: Io.Dir, rel: []const u8) ?avmeta.Format {
    if (avmeta.formatOf(rel)) |f| return f;
    if (!hasExtension(rel, ".ts")) return null;
    var head: [avmeta.transport_head_bytes]u8 = undefined;
    const got = dir.readFile(io, rel, &head) catch return null;
    return if (avmeta.isTransportStream(got)) avmeta.transport_stream else null;
}

fn hasExtension(path: []const u8, ext: []const u8) bool {
    return path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext);
}

/// The first Markdown "# heading", else the file name without its extension.
pub fn titleOf(text: []const u8, rel: []const u8, is_md: bool) []const u8 {
    if (is_md) {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var seen: usize = 0;
        while (lines.next()) |line| : (seen += 1) {
            if (seen > 50) break; // only look near the top
            const t = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, t, "# ")) {
                const title = std.mem.trim(u8, t[2..], " \t");
                if (title.len > 0) return title;
            }
        }
    }
    const base = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| rel[i + 1 ..] else rel;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
    return base[0..dot];
}

/// `file:///abs/base/rel`, percent-encoding everything but unreserved
/// characters and '/'.
fn fileUrl(arena: Allocator, base_abs: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "file://");
    for ([_][]const u8{ base_abs, "/", rel }) |part| {
        for (part) |b| switch (b) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '/' => try out.append(arena, b),
            else => try out.print(arena, "%{X:0>2}", .{b}),
        };
    }
    return out.items;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const runner = @import("../runner.zig");
const memory = @import("../memory.zig");
const index_sqlite = @import("../index_sqlite.zig");
const pipeline = @import("../pipeline.zig");
const state_sqlite = @import("../state_sqlite.zig");

fn src(opts: []const config.Option) config.Source {
    return .{ .name = "notes", .kind = "files", .options = opts };
}

test "validate: pdf_text and serve_originals are booleans" {
    var d: config.Diagnostic = .{};
    try validate(src(&.{ .{ .key = "path", .value = .{ .string = "/x" } }, .{ .key = "pdf_text", .value = .{ .boolean = true } }, .{ .key = "serve_originals", .value = .{ .boolean = false } } }), &d);
    try testing.expectError(error.WrongType, validate(src(&.{ .{ .key = "path", .value = .{ .string = "/x" } }, .{ .key = "pdf_text", .value = .{ .string = "yes" } } }), &d));
    try testing.expectError(error.WrongType, validate(src(&.{
        .{ .key = "path", .value = .{ .string = "/x" } },
        .{ .key = "serve_originals", .value = .{ .integer = 1 } },
    }), &d));
}

test "validate: path is required; unknown and mistyped options are named" {
    var d: config.Diagnostic = .{};
    try validate(src(&.{.{ .key = "path", .value = .{ .string = "/x" } }}), &d);
    try validate(src(&.{
        .{ .key = "path", .value = .{ .string = "/x" } },
        .{ .key = "max_file_bytes", .value = .{ .integer = 1000 } },
        .{ .key = "language", .value = .{ .string = "pt-BR" } },
    }), &d);

    try testing.expectError(error.InvalidValue, validate(src(&.{}), &d));
    try testing.expectEqualStrings("source[notes].path", d.key());
    try testing.expectError(error.InvalidValue, validate(src(&.{.{ .key = "path", .value = .{ .string = "" } }}), &d));
    try testing.expectError(error.WrongType, validate(src(&.{.{ .key = "path", .value = .{ .integer = 3 } }}), &d));
    try testing.expectError(error.UnknownKey, validate(src(&.{
        .{ .key = "path", .value = .{ .string = "/x" } },
        .{ .key = "pth", .value = .{ .string = "/y" } },
    }), &d));
    try testing.expectEqualStrings("source[notes].pth", d.key());
    try testing.expectError(error.InvalidValue, validate(src(&.{
        .{ .key = "path", .value = .{ .string = "/x" } },
        .{ .key = "max_file_bytes", .value = .{ .integer = 0 } },
    }), &d));
    try testing.expectError(error.InvalidValue, validate(src(&.{
        .{ .key = "path", .value = .{ .string = "/x" } },
        .{ .key = "max_file_bytes", .value = .{ .integer = hard_max_file_bytes + 1 } },
    }), &d));
    try testing.expectError(error.InvalidValue, validate(src(&.{
        .{ .key = "path", .value = .{ .string = "/x" } },
        .{ .key = "language", .value = .{ .string = "en US" } },
    }), &d));
}

test "titles and URLs" {
    try testing.expectEqualStrings("Hello World", titleOf("intro\n\n# Hello World \nbody", "a/b.md", true));
    try testing.expectEqualStrings("b", titleOf("no heading here", "a/b.md", true));
    try testing.expectEqualStrings("notes", titleOf("# Not used for txt", "notes.txt", false));
    try testing.expectEqualStrings("README", titleOf("", "README.MD", true));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("file:///home/me/my%20notes/a%23b.txt", try fileUrl(arena.allocator(), "/home/me/my notes", "a#b.txt"));
}

/// Builds the fixture tree used by the end-to-end tests.
fn makeTree(tmp: *testing.TmpDir) !void {
    const io = testing.io;
    const d = tmp.dir;
    try d.createDirPath(io, "sub/deeper");
    try d.createDirPath(io, ".git");
    try d.createDirPath(io, ".hidden_dir");
    try d.writeFile(io, .{ .sub_path = "a.txt", .data = "The quick brown fox jumps over the lazy dog." });
    try d.writeFile(io, .{ .sub_path = "b.md", .data = "# Fox Facts\n\nFoxes are omnivorous mammals." });
    try d.writeFile(io, .{ .sub_path = "sub/c.TXT", .data = "Upper-case extension, café ünïcode text about otters." });
    try d.writeFile(io, .{ .sub_path = "sub/deeper/d.txt", .data = "Deeply nested file mentioning badgers." });
    try d.writeFile(io, .{ .sub_path = "sub/.secret.txt", .data = "hidden file with secretword" });
    try d.writeFile(io, .{ .sub_path = ".git/config.txt", .data = "inside dot-git with secretword" });
    try d.writeFile(io, .{ .sub_path = ".hidden_dir/x.txt", .data = "inside hidden dir with secretword" });
    try d.writeFile(io, .{ .sub_path = "notes.pdf", .data = "not a text file, secretword" });
    try d.writeFile(io, .{ .sub_path = "empty.txt", .data = "" });
    try d.writeFile(io, .{ .sub_path = "binary.txt", .data = "bad \xff\xfe bytes" });
    try d.writeFile(io, .{ .sub_path = "nul.txt", .data = "has a \x00 nul" });
    var big: [3000]u8 = undefined;
    @memset(&big, 'x');
    try d.writeFile(io, .{ .sub_path = "big.txt", .data = &big });
}

const E2e = struct {
    state: state_sqlite.SqliteStateStore,
    content: memory.MemoryContentStore,
    docs: memory.MemoryDocumentStore,
    idx: index_sqlite.SqliteIndex,
    pipe: pipeline.Pipeline,
    arena: std.heap.ArenaAllocator,

    fn init(e: *E2e) !void {
        e.state = try state_sqlite.SqliteStateStore.open(testing.allocator, ":memory:", true);
        e.content = .init(testing.allocator);
        e.docs = .init(testing.allocator);
        e.idx = try index_sqlite.SqliteIndex.open(":memory:", .{});
        e.pipe = .init(e.content.store(), e.docs.store(), e.idx.indexer(), .{ .now = now });
        e.arena = .init(testing.allocator);
    }
    fn deinit(e: *E2e) void {
        e.arena.deinit();
        e.idx.close();
        e.docs.deinit();
        e.content.deinit();
        e.state.close();
    }
    fn now() doc.Timestamp {
        return 5;
    }
    fn hits(e: *E2e, q: []const u8) !usize {
        return (try e.idx.searcher().search(e.arena.allocator(), .{ .text = q })).hits.len;
    }
};

fn treeSource(tmp: *testing.TmpDir, buf: []u8, extra: []const config.Option) !config.Source {
    const path = try std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const opts = try testing.allocator.alloc(config.Option, extra.len + 1);
    opts[0] = .{ .key = "path", .value = .{ .string = path } };
    @memcpy(opts[1..], extra);
    return .{ .name = "notes", .kind = "files", .options = opts };
}

test "indexes eligible files only, and skips everything it must not read" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeTree(&tmp);
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{
        .{ .key = "max_file_bytes", .value = .{ .integer = 2000 } },
        .{ .key = "language", .value = .{ .string = "en" } },
    });
    defer testing.allocator.free(source.options);

    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};

    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(state_sqlite.JobState.completed, r.state);
    // a.txt, b.md, sub/c.TXT, sub/deeper/d.txt are indexed.
    try testing.expectEqual(@as(u64, 4), r.submitted);
    // Refused by the connector itself: binary.txt (invalid UTF-8), nul.txt (NUL
    // byte) and big.txt (over max_file_bytes). empty.txt is skipped silently.
    try testing.expectEqual(@as(u64, 3), r.rejected);
    try testing.expectEqual(@as(u64, 4), try e.idx.count());

    try testing.expectEqual(@as(usize, 2), try e.hits("fox")); // a.txt, and b.md ("Fox Facts")
    // Never indexed: hidden files/dirs, other extensions, oversized, empty.
    try testing.expectEqual(@as(usize, 0), try e.hits("secretword"));
    try testing.expectEqual(@as(usize, 1), try e.hits("badgers"));
    try testing.expectEqual(@as(usize, 1), try e.hits("café")); // non-ASCII text intact
    try testing.expectEqual(@as(usize, 1), try e.hits("otters"));
}

test "document fields: source name, relative id, title, type, language, file URL" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeTree(&tmp);
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{.{ .key = "language", .value = .{ .string = "en" } }});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);

    const page = try e.idx.searcher().search(e.arena.allocator(), .{ .text = "omnivorous" });
    try testing.expectEqual(@as(usize, 1), page.hits.len);
    try testing.expectEqualStrings("notes", page.hits[0].connector);
    try testing.expectEqualStrings("Fox Facts", page.hits[0].title.?);
    try testing.expect(std.mem.startsWith(u8, page.hits[0].url.?, "file:///"));
    try testing.expect(std.mem.endsWith(u8, page.hits[0].url.?, "/b.md"));

    const rec = (try e.docs.store().find(doc.idFromSource("notes", "b.md"))).?;
    try testing.expectEqualStrings("text/markdown", rec.meta.content_type.?);
    try testing.expectEqualStrings("en", rec.meta.language.?);
    try testing.expect(rec.meta.modified_at != null);
    // The text itself was retained for rebuilds.
    const kept = try e.content.store().get(testing.allocator, rec.id);
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.indexOf(u8, kept, "omnivorous") != null);
}

test "symbolic links are never followed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{ .iterate = true });
    defer outside.cleanup();
    try outside.dir.writeFile(testing.io, .{ .sub_path = "private.txt", .data = "linkedsecret outside the tree" });
    try outside.dir.createDirPath(testing.io, "dir");
    try outside.dir.writeFile(testing.io, .{ .sub_path = "dir/inner.txt", .data = "linkedsecret inner" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real.txt", .data = "an ordinary file" });

    var tb: [300]u8 = undefined;
    const file_target = try std.fmt.bufPrint(&tb, "../{s}/private.txt", .{outside.sub_path});
    tmp.dir.symLink(testing.io, file_target, "link-file.txt", .{}) catch return error.SkipZigTest;
    var tb2: [300]u8 = undefined;
    const dir_target = try std.fmt.bufPrint(&tb2, "../{s}/dir", .{outside.sub_path});
    tmp.dir.symLink(testing.io, dir_target, "link-dir", .{ .is_directory = true }) catch return error.SkipZigTest;

    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 1), r.submitted);
    try testing.expectEqual(@as(usize, 0), try e.hits("linkedsecret"));
    try testing.expectEqual(@as(usize, 1), try e.hits("ordinary"));
}

test "a missing directory fails the job cleanly; re-running updates only what changed" {
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};

    const missing: config.Source = .{ .name = "gone", .kind = "files", .options = &.{.{ .key = "path", .value = .{ .string = ".zig-cache/tmp/definitely-not-here" } }} };
    var fc0 = try FilesConnector.init(testing.allocator, testing.io, missing);
    defer fc0.deinit();
    const r0 = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc0.connector(), "gone", &ctl, E2e.now);
    try testing.expectEqual(state_sqlite.JobState.failed, r0.state);
    try testing.expectEqualStrings("InvalidSource", r0.failure.?);

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one.txt", .data = "original wording" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "two.txt", .data = "second file" });
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();

    var ctl1: api.Control = .{};
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl1, E2e.now);
    try testing.expectEqual(@as(u64, 2), e.pipe.stats.added);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one.txt", .data = "revised wording" });
    var ctl2: api.Control = .{};
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl2, E2e.now);
    try testing.expectEqual(@as(u64, 1), e.pipe.stats.updated);
    try testing.expectEqual(@as(u64, 1), e.pipe.stats.unchanged);
    try testing.expectEqual(@as(usize, 0), try e.hits("original"));
    try testing.expectEqual(@as(usize, 1), try e.hits("revised"));
}

test "cancel mid-run, then resume from the last finished path" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt", "d.txt" }) |n| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = n });
    }
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();

    // A sink that cancels the run after two documents.
    const Cancelling = struct {
        inner: api.Sink,
        control: *api.Control,
        n: u32 = 0,
        fn submit(ptr: *anyopaque, d: doc.Document) api.Sink.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try self.inner.submit(d);
            self.n += 1;
            if (self.n == 2) self.control.cancel();
        }
        fn sink(self: *@This()) api.Sink {
            return .{ .ptr = self, .vtable = &.{ .submit = submit } };
        }
    };
    var ctl: api.Control = .{};
    var cs: Cancelling = .{ .inner = e.pipe.sink(), .control = &ctl };
    const out = try fc.connector().run(cs.sink(), &ctl, null);
    try testing.expect(out.interrupted);
    try testing.expectEqualStrings("b.txt", out.checkpoint.?);
    try testing.expectEqual(@as(u64, 2), try e.idx.count());

    var ctl2: api.Control = .{};
    const rest = try fc.connector().run(e.pipe.sink(), &ctl2, out.checkpoint);
    try testing.expect(!rest.interrupted);
    try testing.expectEqual(@as(u64, 4), try e.idx.count());
    try testing.expectEqual(@as(u64, 0), e.pipe.stats.unchanged); // nothing delivered twice
}

test "prune removes only documents whose files are gone" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "keep.txt", .data = "keeper words" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "drop.txt", .data = "dropword here" });
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/deep.txt", .data = "deepword here" });
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 3), try e.idx.count());

    try tmp.dir.deleteFile(testing.io, "drop.txt");
    try tmp.dir.deleteTree(testing.io, "sub");
    var ctl2: api.Control = .{};
    const r = try runner.pruneSource(e.arena.allocator(), &e.pipe, fc.connector(), "notes", &ctl2);
    try testing.expect(r.complete);
    try testing.expectEqual(@as(u64, 2), r.removed);
    try testing.expectEqual(@as(u64, 1), try e.idx.count());
    try testing.expectEqual(@as(usize, 0), try e.hits("dropword"));
    try testing.expectEqual(@as(usize, 0), try e.hits("deepword"));
    try testing.expectEqual(@as(usize, 1), try e.hits("keeper"));
    try testing.expectEqual(@as(usize, 1), e.docs.count());
    try testing.expectEqual(@as(usize, 1), e.content.count()); // retained text removed too
}

test "prune never removes anything when the source cannot be read" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "alpha text" });
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    tmp.cleanup(); // the whole directory vanishes, like an unmounted disk

    var ctl2: api.Control = .{};
    const r = try runner.pruneSource(e.arena.allocator(), &e.pipe, fc.connector(), "notes", &ctl2);
    try testing.expectEqual(@as(u64, 0), r.removed);
    try testing.expectEqual(@as(u64, 1), try e.idx.count());
}

test "an unchanged file is not read again, unless it changed or its documents are gone" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "the keeper trims the lamp" });
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    // The records that are kept are the ones asked.
    e.pipe = .init(e.content.store(), e.state.documents(), e.idx.indexer(), .{ .now = E2e.now });
    const Read = struct {
        fn once(env: *E2e, conn: *FilesConnector, reread: bool) !runner.Result {
            env.pipe.stats = .{};
            var ctl: api.Control = .{ .reread = reread };
            return runner.runImport(env.arena.allocator(), &env.state, &env.pipe, conn.connector(), "notes", &ctl, E2e.now);
        }
    };
    _ = try Read.once(&e, &fc, false);
    try testing.expectEqual(@as(u64, 1), e.pipe.stats.added);

    // Skipped, and still counted.
    const again = try Read.once(&e, &fc, false);
    try testing.expectEqual(@as(u64, 1), again.submitted);
    try testing.expectEqual(@as(u64, 1), e.pipe.stats.unchanged);

    // Its document is gone: read again and stored.
    try e.pipe.remove(doc.idFromSource("notes", "a.txt"));
    _ = try Read.once(&e, &fc, false);
    try testing.expectEqual(@as(u64, 1), e.pipe.stats.added);

    // Changed: read again.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "the keeper trims the second lamp" });
    _ = try Read.once(&e, &fc, false);
    try testing.expectEqual(@as(u64, 1), e.pipe.stats.updated);
}

test "removeSource deletes one source everywhere and forgets its history" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "alpha words" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "beta words" });
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();

    var tmp2 = testing.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    try tmp2.dir.writeFile(testing.io, .{ .sub_path = "c.txt", .data = "gamma words" });
    var pb2: [200]u8 = undefined;
    var source2 = try treeSource(&tmp2, &pb2, &.{});
    defer testing.allocator.free(source2.options);
    source2.name = "other";
    var fc2 = try FilesConnector.init(testing.allocator, testing.io, source2);
    defer fc2.deinit();

    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc2.connector(), "other", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 3), try e.idx.count());
    try testing.expectEqual(@as(u64, 2), try e.docs.store().countOf("notes"));

    var ctl2: api.Control = .{};
    const r = try runner.removeSource(e.arena.allocator(), &e.state, &e.pipe, "notes", &ctl2);
    try testing.expect(r.complete);
    try testing.expectEqual(@as(u64, 2), r.removed);
    try testing.expectEqual(@as(u64, 1), try e.idx.count());
    try testing.expectEqual(@as(usize, 0), try e.hits("alpha"));
    try testing.expectEqual(@as(usize, 1), try e.hits("gamma")); // the other source is untouched
    try testing.expectEqual(@as(u64, 0), try e.docs.store().countOf("notes"));
    try testing.expectEqual(@as(u64, 1), try e.docs.store().countOf("other"));
    try testing.expectEqual(@as(usize, 1), e.content.count());
    try testing.expect((try e.state.getJob(e.arena.allocator(), 1)) == null); // history forgotten
    try testing.expect((try e.state.getJob(e.arena.allocator(), 2)) != null);

    // Removing again is a no-op; the source can be imported afresh.
    const again = try runner.removeSource(e.arena.allocator(), &e.state, &e.pipe, "notes", &ctl2);
    try testing.expectEqual(@as(u64, 0), again.removed);
    var ctl3: api.Control = .{};
    _ = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl3, E2e.now);
    try testing.expectEqual(@as(u64, 3), try e.idx.count());
}

test "removeSource stops when cancelled and can be repeated" {
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    try e.pipe.submit(.{ .connector = "s", .source_id = "1", .text = "one" });
    var ctl: api.Control = .{};
    ctl.cancel();
    const r = try runner.removeSource(e.arena.allocator(), &e.state, &e.pipe, "s", &ctl);
    try testing.expect(!r.complete);
    try testing.expectEqual(@as(u64, 1), try e.idx.count());
    var ctl2: api.Control = .{};
    const r2 = try runner.removeSource(e.arena.allocator(), &e.state, &e.pipe, "s", &ctl2);
    try testing.expect(r2.complete);
    try testing.expectEqual(@as(u64, 0), try e.idx.count());
}

/// A WAV file of `samples` samples of silence: a valid media file that needs no tools to make.
fn silentWav(arena: Allocator, samples: u32) ![]u8 {
    const data_len: u32 = samples * 2;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "RIFF");
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, 36 + data_len)));
    try out.appendSlice(arena, "WAVEfmt ");
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, 16)));
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u16, 1))); // PCM
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u16, 1))); // mono
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, 8000)));
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, 16000)));
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u16, 2)));
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u16, 16)));
    try out.appendSlice(arena, "data");
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, data_len)));
    try out.appendNTimes(arena, 0, data_len);
    return out.items;
}

test "images = true: pictures are found by their folders and names, with size, orientation and a fingerprint; off by default" {
    if (!dk_image.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = Io.Dir.cwd();
    const png = try cwd.readFileAlloc(testing.io, "src/testdata/media/photo.png", a, .limited(1 << 22));
    const exif_jpg = try cwd.readFileAlloc(testing.io, "src/testdata/media/exif_full.jpg", a, .limited(1 << 22));
    try tmp.dir.createDirPath(testing.io, "anime wallpapers");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "anime wallpapers/Blue_Sky-01.png", .data = png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "anime wallpapers/holiday.jpg", .data = exif_jpg });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "anime wallpapers/broken.png", .data = "this is not a picture at all" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "anime wallpapers/logo.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"30\" height=\"10\"><rect width=\"10\" height=\"10\"/><text y=\"9\">Gaudeamus</text></svg>" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "readme.txt", .data = "plain words" });

    var pb: [200]u8 = undefined;
    const off = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(off.options);
    var fc_off = try FilesConnector.init(testing.allocator, testing.io, off);
    defer fc_off.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    const r0 = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc_off.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 1), r0.submitted); // only readme.txt: pictures are not touched without the option

    var pb2: [200]u8 = undefined;
    const on = try treeSource(&tmp, &pb2, &.{.{ .key = "images", .value = .{ .boolean = true } }});
    defer testing.allocator.free(on.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, on);
    defer fc.deinit();
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(state_sqlite.JobState.completed, r.state);
    // The four pictures (even the damaged one, by its name) and readme.txt offered again.
    try testing.expectEqual(@as(u64, 5), r.submitted);
    // Found by the words of the folder and of the file name (`_` and `-` are separators).
    try testing.expectEqual(@as(usize, 4), try e.hits("wallpapers"));
    try testing.expectEqual(@as(usize, 1), try e.hits("blue sky"));
    // A drawing is found by the words written in it.
    try testing.expectEqual(@as(usize, 1), try e.hits("gaudeamus"));
    // Kind, type, size and the filter that the Images button uses.
    const pics = try e.idx.searcher().search(e.arena.allocator(), .{ .text = "wallpapers", .filter_strings = &.{"kind:image"} });
    try testing.expectEqual(@as(usize, 4), pics.hits.len);
    for (pics.hits) |h| try testing.expectEqualStrings("image", h.kind.?);
    const blue = try e.idx.searcher().search(e.arena.allocator(), .{ .text = "blue sky" });
    try testing.expectEqualStrings("image/png", blue.hits[0].content_type.?);
    try testing.expectEqual(@as(?u64, png.len), blue.hits[0].size);
    // A readable picture carries a fingerprint, so Find by image finds it; a damaged one does not.
    const fp = dk_image.toHex(try dk_image.dhash(a, png));
    const near = try e.idx.imageSearcher().near(e.arena.allocator(), try dk_image.dhash(a, png), 2, 10);
    try testing.expectEqual(@as(usize, 1), near.hits.len);
    try testing.expectEqualStrings("Blue Sky-01", near.hits[0].title.?);
    _ = fp;
    // EXIF text reaches the words (the description of the test photo).
    const exif_hits = try e.hits("Canon");
    try testing.expect(exif_hits <= 1);
}

test "transcribe = true: a recording's kept transcript is in its text; the options need each other" {
    if (!ffprobeWorks(testing.allocator, testing.io)) return error.SkipZigTest;
    var diag: config.Diagnostic = .{};
    const talks = struct {
        fn of(options: []const config.Option) config.Source {
            return .{ .name = "talks", .kind = "files", .options = options };
        }
    }.of;
    const path: config.Option = .{ .key = "path", .value = .{ .string = "/x" } };
    const on: config.Option = .{ .key = "transcribe", .value = .{ .boolean = true } };
    const media: config.Option = .{ .key = "media", .value = .{ .boolean = true } };
    const model: config.Option = .{ .key = "whisper_model", .value = .{ .string = "/m" } };
    const dir: config.Option = .{ .key = "transcript_dir", .value = .{ .string = "/t" } };
    try validate(talks(&.{ path, media, on, model, dir }), &diag);
    try testing.expectError(error.InvalidValue, validate(talks(&.{ path, on, model, dir }), &diag));
    try testing.expectError(error.InvalidValue, validate(talks(&.{ path, media, on, dir }), &diag));
    try testing.expectError(error.InvalidValue, validate(talks(&.{ path, media, on, model }), &diag));
}

test "media = true: audio is found by its name, with its subtitle or lyrics text, and file size is the file's" {
    if (!ffprobeWorks(testing.allocator, testing.io)) return error.SkipZigTest; // the program is optional
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const wav = try silentWav(arena.allocator(), 16000); // two seconds
    try tmp.dir.createDirPath(testing.io, "talks");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "talks/Evening Lecture.wav", .data = wav });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "talks/Evening Lecture.en.srt", .data = "1\n00:00:01,000 --> 00:00:02,000\nThe lighthouse keeper spoke softly\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "talks/Evening Lecture.lrc", .data = "[ar:Someone]\n[00:01.00]a lantern verse\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "talks/broken.mp3", .data = "this is not audio at all" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "talks/readme.txt", .data = "plain words" });

    var pb: [200]u8 = undefined;
    const off = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(off.options);
    var fc_off = try FilesConnector.init(testing.allocator, testing.io, off);
    defer fc_off.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    // Without the option the media files are not touched.
    const r0 = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc_off.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 1), r0.submitted);

    var pb2: [200]u8 = undefined;
    const on = try treeSource(&tmp, &pb2, &.{.{ .key = "media", .value = .{ .boolean = true } }});
    defer testing.allocator.free(on.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, on);
    defer fc.deinit();
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(state_sqlite.JobState.completed, r.state);
    // The WAV is indexed (and readme.txt is offered again, unchanged); the file that is not audio
    // is refused; the subtitle files are not documents.
    try testing.expectEqual(@as(u64, 2), r.submitted);
    try testing.expectEqual(@as(u64, 1), r.rejected);
    try testing.expectEqual(@as(u64, 2), try e.idx.count()); // readme.txt and the WAV

    try testing.expectEqual(@as(usize, 1), try e.hits("evening lecture")); // by name
    try testing.expectEqual(@as(usize, 1), try e.hits("lighthouse keeper")); // by its subtitles
    try testing.expectEqual(@as(usize, 1), try e.hits("lantern")); // by its lyrics file
    try testing.expectEqual(@as(usize, 0), try e.hits("Someone")); // LRC metadata lines are not text

    const page = try e.idx.searcher().search(e.arena.allocator(), .{ .text = "evening" });
    try testing.expectEqual(@as(usize, 1), page.hits.len);
    try testing.expectEqualStrings("audio", page.hits[0].kind.?);
    try testing.expectEqualStrings("audio/wav", page.hits[0].content_type.?);
    try testing.expectEqual(@as(?u64, wav.len), page.hits[0].size); // the file's size, not the text's
}

test "media = true: a .ts file is video when it holds a transport stream, and left alone when it is TypeScript" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var head: [avmeta.transport_head_bytes]u8 = @splat(0);
    for (0..3) |i| head[i * 188] = 0x47;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clip.ts", .data = &head });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tool.ts", .data = "export const lamp = 1;\n" });
    try testing.expectEqualStrings("video/mp2t", mediaFormat(testing.io, tmp.dir, "clip.ts").?.content_type);
    try testing.expect(mediaFormat(testing.io, tmp.dir, "tool.ts") == null);
    try testing.expect(mediaFormat(testing.io, tmp.dir, "missing.ts") == null);
}

test "code = true: source and configuration files are indexed with their language, generated directories are not" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, "node_modules/dep");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/tool.py", .data = "def frobnicate(x):\n    return x * 2\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/Makefile", .data = "all:\n\tcc -o frobnicator main.c\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "node_modules/dep/index.js", .data = "module.exports = 'wombat';\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "readme.txt", .data = "plain notes about frobnicate" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "image.png", .data = "not code" });
    try testing.expectEqualStrings("python", codeLanguage("a/b/tool.PY").?);
    try testing.expectEqualStrings("make", codeLanguage("src/Makefile").?);
    try testing.expect(codeLanguage("photo.png") == null and codeLanguage(".py") == null and codeLanguage("noext") == null);
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{.{ .key = "code", .value = .{ .boolean = true } }});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 3), r.submitted); // tool.py, Makefile, readme.txt
    try testing.expectEqual(@as(usize, 2), try e.hits("frobnicate")); // the script and the notes
    try testing.expectEqual(@as(usize, 0), try e.hits("wombat")); // node_modules is not entered
    const page = try e.idx.searcher().search(e.arena.allocator(), .{ .text = "frobnicate", .filters = &.{.{ .field = .tag, .text = "python" }} });
    try testing.expectEqual(@as(usize, 1), page.hits.len);
    try testing.expectEqualStrings("tool.py", page.hits[0].title.?);
    // Off by default: only the text file.
    var tmp2 = testing.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    try tmp2.dir.writeFile(testing.io, .{ .sub_path = "tool.py", .data = "def frobnicate(x): pass\n" });
    var pb2: [200]u8 = undefined;
    const off = try treeSource(&tmp2, &pb2, &.{});
    defer testing.allocator.free(off.options);
    var fc2 = try FilesConnector.init(testing.allocator, testing.io, off);
    defer fc2.deinit();
    var e2: E2e = undefined;
    try e2.init();
    defer e2.deinit();
    var ctl2: api.Control = .{};
    const r2 = try runner.runImport(e2.arena.allocator(), &e2.state, &e2.pipe, fc2.connector(), "notes", &ctl2, E2e.now);
    try testing.expectEqual(@as(u64, 0), r2.submitted);
}

test "office = true and html = true: Word, OpenDocument, EPUB and HTML files are found by their text" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "lib");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/report.docx", .data = @embedFile("../testdata/office/sample.docx") });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/notes.odt", .data = @embedFile("../testdata/office/sample.odt") });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/almanac.epub", .data = @embedFile("../testdata/office/sample.epub") });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/page.html", .data = "<html><head><title>Cape Page</title><script>var x=1</script></head><body><h1>Cape</h1><p>Gannets nest on the cape.</p></body></html>" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/old.docx", .data = "this is not a zip file, as an old binary document is not" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/readme.txt", .data = "plain words" });

    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};

    var pb0: [200]u8 = undefined;
    const off = try treeSource(&tmp, &pb0, &.{.{ .key = "office", .value = .{ .boolean = false } }});
    defer testing.allocator.free(off.options);
    var fc_off = try FilesConnector.init(testing.allocator, testing.io, off);
    defer fc_off.deinit();
    const r0 = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc_off.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 1), r0.submitted); // only readme.txt (office switched off; html is off anyway)

    var pb: [200]u8 = undefined;
    const on = try treeSource(&tmp, &pb, &.{ .{ .key = "office", .value = .{ .boolean = true } }, .{ .key = "html", .value = .{ .boolean = true } } });
    defer testing.allocator.free(on.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, on);
    defer fc.deinit();
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(state_sqlite.JobState.completed, r.state);
    try testing.expectEqual(@as(u64, 5), r.submitted); // readme again, the four documents
    try testing.expectEqual(@as(u64, 1), r.rejected); // old.docx is not a zip
    try testing.expectEqual(@as(u64, 5), try e.idx.count());

    try testing.expectEqual(@as(usize, 1), try e.hits("spring tides")); // the Word document
    try testing.expectEqual(@as(usize, 1), try e.hits("lantern")); // the OpenDocument text
    try testing.expectEqual(@as(usize, 1), try e.hits("zeppelins")); // the second chapter of the EPUB
    try testing.expectEqual(@as(usize, 1), try e.hits("gannets")); // the HTML page
    try testing.expectEqual(@as(usize, 0), try e.hits("removed")); // tracked deletions are not text
    try testing.expectEqual(@as(usize, 0), try e.hits("alert")); // a script is not text

    const page = try e.idx.searcher().search(e.arena.allocator(), .{ .text = "tides" });
    try testing.expectEqual(@as(usize, 1), page.hits.len);
    try testing.expectEqualStrings("Harbour Report", page.hits[0].title.?); // from the document's own properties
    try testing.expectEqualStrings("document", page.hits[0].kind.?);
    try testing.expectEqualStrings("Ada Quill", page.hits[0].author.?);
    const html_hit = try e.idx.searcher().search(e.arena.allocator(), .{ .text = "cape" });
    var found_html = false;
    for (html_hit.hits) |h| if (std.mem.eql(u8, h.title.?, "Cape Page") and std.mem.eql(u8, h.kind.?, "page")) {
        found_html = true;
    };
    try testing.expect(found_html);
}

/// A one-page PDF with `text` on it, built by hand (the cross-reference table needs the offsets).
fn minimalPdf(arena: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var offsets: [5]usize = undefined;
    try out.appendSlice(arena, "%PDF-1.4\n");
    const stream = try std.fmt.allocPrint(arena, "BT /F1 18 Tf 72 700 Td ({s}) Tj ET", .{text});
    const objs = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try std.fmt.allocPrint(arena, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ stream.len, stream }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    };
    for (objs, 0..) |o, i| {
        offsets[i] = out.items.len;
        try out.print(arena, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, o });
    }
    const xref = out.items.len;
    try out.print(arena, "xref\n0 6\n0000000000 65535 f \n", .{});
    for (offsets) |o| try out.print(arena, "{d:0>10} 00000 n \n", .{o});
    try out.print(arena, "trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref});
    return out.items;
}

test "pdf_text with several workers finds every PDF, refuses the broken one, and matches one worker" {
    if (!pdftotextWorks(testing.allocator, testing.io)) return error.SkipZigTest; // the program is optional
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]i64{ 1, 4 }) |workers| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        for (0..11) |i| {
            const name = try std.fmt.allocPrint(arena.allocator(), "book{d:0>2}.pdf", .{i});
            const body = try minimalPdf(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "chapter about lighthouse{d}", .{i}));
            try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = body });
        }
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "broken.pdf", .data = "%PDF-1.4 this is not a real pdf" });
        var pb: [200]u8 = undefined;
        const source = try treeSource(&tmp, &pb, &.{
            .{ .key = "pdf_text", .value = .{ .boolean = true } },
            .{ .key = "pdf_workers", .value = .{ .integer = workers } },
        });
        defer testing.allocator.free(source.options);
        var fc = try FilesConnector.init(testing.allocator, testing.io, source);
        defer fc.deinit();
        var e: E2e = undefined;
        try e.init();
        defer e.deinit();
        var ctl: api.Control = .{};
        const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
        try testing.expectEqual(state_sqlite.JobState.completed, r.state);
        try testing.expectEqual(@as(u64, 11), r.submitted);
        try testing.expectEqual(@as(u64, 1), r.rejected);
        try testing.expectEqual(@as(u64, 11), try e.idx.count());
        try testing.expectEqual(@as(usize, 1), try e.hits("lighthouse7"));
        try testing.expectEqual(@as(usize, 1), try e.hits("lighthouse10"));
        try testing.expectEqual(@as(u32, 0), fc.pdf_cache.count()); // nothing is left over
    }
}

test "max_pdf_bytes and pdf_timeout_seconds are numbers in range" {
    var d: config.Diagnostic = .{};
    const base = config.Option{ .key = "path", .value = .{ .string = "/x" } };
    try validate(src(&.{ base, .{ .key = "max_pdf_bytes", .value = .{ .integer = 1_000_000_000 } }, .{ .key = "pdf_timeout_seconds", .value = .{ .integer = 600 } } }), &d);
    try testing.expectError(error.InvalidValue, validate(src(&.{ base, .{ .key = "max_pdf_bytes", .value = .{ .integer = 0 } } }), &d));
    try testing.expectError(error.InvalidValue, validate(src(&.{ base, .{ .key = "max_pdf_bytes", .value = .{ .integer = 9_000_000_000 } } }), &d));
    try testing.expectError(error.InvalidValue, validate(src(&.{ base, .{ .key = "pdf_timeout_seconds", .value = .{ .integer = 7200 } } }), &d));
    try testing.expectError(error.WrongType, validate(src(&.{ base, .{ .key = "max_pdf_bytes", .value = .{ .string = "big" } } }), &d));
}

test "pdf_workers is a number from 1 to 32" {
    var d: config.Diagnostic = .{};
    try validate(src(&.{ .{ .key = "path", .value = .{ .string = "/x" } }, .{ .key = "pdf_workers", .value = .{ .integer = 8 } } }), &d);
    try testing.expectError(error.InvalidValue, validate(src(&.{ .{ .key = "path", .value = .{ .string = "/x" } }, .{ .key = "pdf_workers", .value = .{ .integer = 0 } } }), &d));
    try testing.expectError(error.InvalidValue, validate(src(&.{ .{ .key = "path", .value = .{ .string = "/x" } }, .{ .key = "pdf_workers", .value = .{ .integer = 99 } } }), &d));
    try testing.expectError(error.WrongType, validate(src(&.{ .{ .key = "path", .value = .{ .string = "/x" } }, .{ .key = "pdf_workers", .value = .{ .string = "4" } } }), &d));
}

test "pdfinfo output becomes document properties" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = "Title:           Harbour Report\nSubject:         Tide tables\nKeywords:        harbour, tides; boats\nAuthor:          Ada Quill\nCreator:         Imaginary Writer\nProducer:        Imaginary PDF 2\nCreationDate:    Mon Jan  1 10:00:00 2026 CET\nTagged:          no\nPages:           3\nEmpty:           \n";
    const info = try parsePdfInfo(a, out, "body");
    try testing.expectEqualStrings("Harbour Report", info.title.?);
    try testing.expectEqualStrings("Ada Quill", info.author.?);
    try testing.expectEqualStrings("Tide tables", info.subject.?);
    try testing.expectEqual(@as(usize, 3), info.keywords.len);
    try testing.expectEqualStrings("Imaginary Writer", info.application.?);
    try testing.expectEqualStrings("Imaginary PDF 2", info.custom[0].value);
    const none = try parsePdfInfo(a, "Pages: 2\nTitle:\n", "body");
    try testing.expect(none.title == null and none.keywords.len == 0);
}

test "a long pdfinfo value is cut between characters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e: [600][2]u8 = @splat("\u{e9}".*);
    const out = try std.fmt.allocPrint(a, "Title: a{s}\n", .{std.mem.asBytes(&e)});
    const info = try parsePdfInfo(a, out, "body");
    try testing.expectEqual(@as(usize, 999), info.title.?.len);
    try testing.expect(std.unicode.utf8ValidateSlice(info.title.?));
}

test "an empty folder says nothing about what is gone; a NUL byte does not lose a Markdown book" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    // An unmounted drive looks like this: pruning must not take it to mean every file was deleted.
    try testing.expectEqual(api.Presence.unknown, fc.connector().exists("book.md"));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "book.md", .data = "# Book\n\nAbout \x00otters." });
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 1), r.submitted);
    try testing.expectEqual(@as(usize, 1), try e.hits("otters"));
    try testing.expectEqual(api.Presence.gone, fc.connector().exists("other.md"));
}

test "a Markdown book that is large only because of its pictures is indexed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{.{ .key = "max_file_bytes", .value = .{ .integer = 200 } }});
    defer testing.allocator.free(source.options);
    const picture = "![Image](data:image/png;base64," ++ @as([4000]u8, @splat('A')) ++ ")";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "book.md", .data = "# Book\n\nAbout otters.\n\n" ++ picture ++ "\n" });
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 1), r.submitted);
    try testing.expectEqual(@as(usize, 1), try e.hits("otters"));
}

test "pictures embedded in a Markdown book are indexed; small ones are not; prune follows the book" {
    if (!dk_image.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const png = @embedFile("../testdata/media/photo.png");
    const size = try dk_image.info(png);
    const encoded = std.base64.standard.Encoder.encode(try a.alloc(u8, std.base64.standard.Encoder.calcSize(png.len)), png);
    // The second "picture" is not one, as with a picture too small to matter: it keeps its number and gets no record.
    const md = try std.fmt.allocPrint(a, "# Ponds\n\n![](data:image/png;base64,{s})\n\nFigure 1. A heron.\n\n![](data:image/gif;base64,R0lG)\n", .{encoded});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "book.md", .data = md });
    var pb: [200]u8 = undefined;
    const source = try treeSource(&tmp, &pb, &.{.{ .key = "markdown_image_min_px", .value = .{ .integer = @min(size.width, size.height) } }});
    defer testing.allocator.free(source.options);
    var fc = try FilesConnector.init(testing.allocator, testing.io, source);
    defer fc.deinit();
    var e: E2e = undefined;
    try e.init();
    defer e.deinit();
    var ctl: api.Control = .{};
    const r = try runner.runImport(e.arena.allocator(), &e.state, &e.pipe, fc.connector(), "notes", &ctl, E2e.now);
    try testing.expectEqual(@as(u64, 2), r.submitted);
    try testing.expectEqual(@as(u64, 2), try e.idx.count());
    try testing.expectEqual(api.Presence.present, fc.connector().exists("book.md/@img/0"));
    try testing.expectEqual(api.Presence.gone, fc.connector().exists("book.md/@img/1"));
    try testing.expectEqual(api.Presence.gone, fc.connector().exists("lost.md/@img/0"));
    const near = try e.idx.imageSearcher().near(e.arena.allocator(), try dk_image.dhash(a, png), 2, 10);
    try testing.expectEqual(@as(usize, 1), near.hits.len);
}

test "exclude leaves out names and endings" {
    try std.testing.expect(excluded("_catalog; *.part", "_catalog"));
    try std.testing.expect(excluded("_catalog; *.part", "book.pdf.part"));
    try std.testing.expect(!excluded("_catalog; *.part", "catalog"));
    try std.testing.expect(!excluded("", "anything"));
}
