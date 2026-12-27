// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! One view of a publication whatever its format (SPEC §4.3, decision 0004):
//! metadata, resources, reading order and navigation. They are built at `open`;
//! resource bytes are read on demand. Anything this model does not carry is
//! reachable through `source`.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;
const detect = @import("detect.zig");
const zip = @import("zip.zig");
const block_list = @import("blocks.zig");
const shown = @import("text.zig");
const fold = @import("unicode/fold.zig");
const Epub = @import("formats/epub/epub.zig").Epub;
const package = @import("formats/epub/package.zig");
const nav = @import("formats/epub/nav.zig");
const accessibility = @import("formats/epub/accessibility.zig");
const daisy = @import("formats/daisy/book.zig");
const ncc = @import("formats/daisy/ncc.zig");
const daisy3 = @import("formats/daisy/daisy3.zig");
const smil = @import("smil.zig");
const Mobi = @import("formats/mobi/mobi.zig").Mobi;
const markup = @import("formats/mobi/markup.zig");
const kf8 = @import("formats/mobi/kf8.zig");
const split = @import("formats/mobi/split.zig");
const fb2 = @import("formats/fb2/fb2.zig");
const comic = @import("formats/comic/comic.zig");
const rar = @import("rar.zig");
const sevenz = @import("sevenz.zig");
const tar = @import("tar.zig");

pub const Format = detect.Format;

pub const Source = union(enum) {
    epub: Epub,
    daisy: daisy.Book,
    daisy3: daisy3.Book,
    mobi: Mobi,
    /// An AZW3 book whose structure could be read.
    kf8: Kf8,
    fb2: fb2.Book,
    /// A CBZ, CBR, CB7 or CBT comic.
    comic: comic.Book,
};

pub const Kf8 = struct {
    mobi: Mobi,
    book: kf8.Book,

    pub fn deinit(k: *Kf8) void {
        k.book.deinit();
        k.mobi.deinit();
    }
};

pub const Contributor = struct {
    name: []const u8,
    /// A MARC relator code such as `aut` or `ill` where the book gives one.
    role: []const u8,
    /// The name as it should be sorted.
    file_as: []const u8,
    /// A primary creator, not a secondary contributor.
    creator: bool,
};

pub const Claim = struct {
    property: accessibility.Property,
    value: []const u8,
};

/// Absent values are "" or empty. All text is UTF-8 without control
/// characters (`description` keeps tabs and line feeds). The same holds for
/// the labels of the contents trees.
pub const Metadata = struct {
    titles: []const []const u8 = &.{},
    contributors: []const Contributor = &.{},
    languages: []const []const u8 = &.{},
    identifier: []const u8 = "",
    publisher: []const u8 = "",
    date: []const u8 = "",
    description: []const u8 = "",
    subjects: []const []const u8 = &.{},
    rights: []const u8 = "",
    accessibility: []const Claim = &.{},
    /// Total playing time as the book declares it.
    duration_us: ?u64 = null,
    /// The series the book belongs to and its place in it (FictionBook and
    /// comics).
    series: []const u8 = "",
    series_number: []const u8 = "",
    /// Pages turn from right to left (EPUB, comics).
    right_to_left: bool = false,
};

pub const Resource = struct {
    /// A path inside the publication; see `local`. It is as stored, so unlike
    /// the other strings of the model it may hold control characters.
    path: []const u8,
    /// As declared (EPUB) or inferred (others); "" if unknown.
    media_type: []const u8,
    /// False when `path` is the reference as written, because it is remote or
    /// not a safe path. Such a resource cannot be read.
    local: bool = true,
};

/// One step of the reading order. Indexes are into `resources`.
pub const Section = struct {
    /// The text; null for audio without a text document.
    document: ?u32,
    /// The SMIL file that synchronizes audio with the text, if any.
    overlay: ?u32,
    linear: bool = true,
};

pub const Target = struct {
    resource: u32,
    /// Part after `#`; "".
    fragment: []const u8,
    /// The section that shows the resource, if one does.
    section: ?u32,
};

pub const Node = struct {
    label: []const u8,
    /// Null for a heading that leads nowhere in this publication.
    target: ?Target,
    children: []const Node = &.{},
};

/// An NCX `navList`: a list of targets of one kind, such as a book's
/// illustrations.
pub const NavList = struct {
    /// Its `class`, as written; "" if none.
    kind: []const u8,
    label: []const u8,
    targets: []const Node,
};

/// An EPUB `collection` (EPUB 3.3 §5.7): a role such as `index` or
/// `dictionary`, and the resources and collections in it.
pub const Collection = struct {
    role: []const u8,
    title: []const u8,
    /// The links that lead to a resource of the publication, with their
    /// fragments.
    targets: []const Target,
    children: []const Collection,
};

/// Resources by path. A name is looked up as written, then lower-cased, then
/// in Unicode normalization form D, so that a link spelled differently from
/// the file it names still leads there (as `Epub.readItem` does). Exact names
/// win.
const PathIndex = struct {
    /// Exact paths, then the lower-cased ones.
    names: std.StringHashMapUnmanaged(u32) = .empty,
    /// Non-ASCII paths in form D.
    normal: std.StringHashMapUnmanaged(u32) = .empty,

    /// Keys are allocated from `a`, which must outlive the index.
    fn build(a: mem.Allocator, resources: []const Resource) mem.Allocator.Error!PathIndex {
        var index: PathIndex = .{};
        for ([_]bool{ false, true }) |folded| {
            for (resources, 0..) |r, i| {
                if (!r.local) continue;
                const key = if (folded) try std.ascii.allocLowerString(a, r.path) else r.path;
                const slot = try index.names.getOrPut(a, key);
                if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
            }
        }
        for (resources, 0..) |r, i| {
            if (!r.local or isAscii(r.path)) continue;
            const slot = try index.normal.getOrPut(a, try fold.nfdUtf8(a, r.path));
            if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
        }
        return index;
    }

    fn find(index: *const PathIndex, path: []const u8) ?u32 {
        if (index.names.get(path)) |i| return i;
        // Room for the longest path and its copies.
        var buffer: [32 * package.max_path_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const a = fixed.allocator();
        const lower = std.ascii.allocLowerString(a, path) catch return null;
        if (index.names.get(lower)) |i| return i;
        if (isAscii(path)) return null;
        const form_d = fold.nfdUtf8(a, path) catch return null;
        return index.normal.get(form_d);
    }

    fn isAscii(s: []const u8) bool {
        for (s) |c| if (c >= 0x80) return false;
        return true;
    }
};

pub const Publication = struct {
    arena: std.heap.ArenaAllocator,
    format: Format,
    source: Source,
    metadata: Metadata,
    resources: []const Resource,
    sections: []const Section,
    section_of: []const ?u32 = &.{},
    toc: []const Node,
    page_list: []const Node,
    landmarks: []const Node,
    /// The lists of targets of one kind that an NCX holds besides its contents
    /// and page list (`navList`); empty for other navigation.
    nav_lists: []const NavList = &.{},
    /// An EPUB's `collection`s, outermost first; empty for other formats.
    collections: []const Collection = &.{},
    /// The cover picture, if the book says which it is.
    cover: ?u32 = null,
    /// The size books are laid out into, for style sheets that ask (`@media
    /// (min-width: ...)`); with null, no size condition holds. It affects
    /// `blocks`, so change it only while no call to that is running.
    viewport: ?block_list.style.Viewport = null,
    /// A MOBI book's text, converted and cut up at `open`; its parts are the
    /// first resources. Empty if it could not be converted.
    mobi_parts: []const []const u8 = &.{},
    /// Resource index by path, by lower-cased path and by normalized path.
    by_path: PathIndex = .{},
    /// Why navigation or part of the reading order is missing, if it could not
    /// be read; `open` does not fail for that.
    problem: ?Diagnostic,

    /// Opens an EPUB, DAISY 2.02, DAISY 3, MOBI, AZW3, FictionBook or comic
    /// (CBZ, CBR, CB7 or CBT) publication. `bytes` must outlive it. A CB7 may
    /// keep what it decompresses, allocated with `gpa`: if several threads
    /// read it, `gpa` must allow that.
    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Publication {
        if (rar.isRar(bytes)) {
            const archive = try rar.Archive.open(gpa, bytes, limits, diag);
            return build(gpa, .cbr, .{ .comic = try comic.Book.openRar(gpa, archive, diag) });
        }
        if (sevenz.is7z(bytes)) {
            const archive = try sevenz.Archive.open(gpa, bytes, limits, diag);
            return build(gpa, .cb7, .{ .comic = try comic.Book.openSevenz(gpa, archive, diag) });
        }
        if (!mem.startsWith(u8, bytes, "PK")) {
            const format = try detect.detect(gpa, bytes, limits);
            if (format == .cbt) {
                const archive = try tar.Archive.open(gpa, bytes, limits, diag);
                return build(gpa, format, .{ .comic = try comic.Book.openTar(gpa, archive, diag) });
            }
            if (format == .fb2) return build(gpa, format, .{ .fb2 = try fb2.Book.open(gpa, bytes, limits, diag) });
            if (format != .mobi and format != .azw3) return unsupported(format, diag);
            return build(gpa, format, .{ .mobi = try Mobi.open(gpa, bytes, limits, diag) });
        }
        // A damaged ZIP fails here, with the reason. A tar comic whose first
        // member is named "PK..." is not a ZIP.
        const archive = zip.Archive.open(gpa, bytes, limits, diag) catch |err| {
            if (err == error.InvalidArchive and tar.isTar(bytes)) {
                if (diag) |d| d.* = .{};
                const tarball = try tar.Archive.open(gpa, bytes, limits, diag);
                return build(gpa, .cbt, .{ .comic = try comic.Book.openTar(gpa, tarball, diag) });
            }
            return err;
        };
        return fromArchive(gpa, archive, diag);
    }

    /// Opens an unzipped EPUB or DAISY book. `dir` must have been opened for
    /// iteration and must stay open as long as the publication; see
    /// `zip.Archive.openDirectory`.
    pub fn openDirectory(gpa: mem.Allocator, io: std.Io, dir: std.Io.Dir, limits: Limits, diag: ?*Diagnostic) Error!Publication {
        return fromArchive(gpa, try zip.Archive.openDirectory(gpa, io, dir, limits, diag), diag);
    }

    /// Takes ownership of `archive`.
    fn fromArchive(gpa: mem.Allocator, archive: zip.Archive, diag: ?*Diagnostic) Error!Publication {
        var owned = archive;
        const format = detect.detectArchive(gpa, &owned) catch |err| {
            owned.deinit();
            return err;
        };
        // The format types own the archive from here, also when they fail.
        const source: Source = switch (format) {
            .epub => .{ .epub = try Epub.openArchive(gpa, owned, diag) },
            .daisy_2_02 => .{ .daisy = try daisy.Book.openArchive(gpa, owned, diag) },
            .daisy_3 => .{ .daisy3 = try daisy3.Book.openArchive(gpa, owned, diag) },
            .fb2 => blk: {
                defer owned.deinit();
                // Detection found exactly one.
                const bytes = try owned.read(gpa, detect.fictionBookEntry(&owned).?, diag);
                defer gpa.free(bytes);
                break :blk .{ .fb2 = try fb2.Book.open(gpa, bytes, owned.limits, diag) };
            },
            .cbz => .{ .comic = try comic.Book.openArchive(gpa, owned, diag) },
            .mobi, .azw3, .cbr, .cb7, .cbt, .zip, .unknown => {
                owned.deinit();
                return unsupported(format, diag);
            },
        };
        return build(gpa, format, source);
    }

    fn unsupported(format: Format, diag: ?*Diagnostic) Error {
        Diagnostic.report(diag, .format_unsupported, @tagName(format), null);
        return error.Unsupported;
    }

    /// The KF8 half of a combined file, put together; null if there is none.
    /// On success `m` has become that half.
    fn kf8Half(gpa: mem.Allocator, m: *Mobi, diag: *Diagnostic) Error!?kf8.Book {
        var half = try m.kf8Half(diag) orelse return null;
        errdefer m.discard(half);
        const book = try kf8.read(gpa, &half, diag);
        m.adopt(half);
        return book;
    }

    /// Takes ownership of `opened`.
    fn build(gpa: mem.Allocator, format: Format, opened: Source) Error!Publication {
        var source = opened;
        // Why an AZW3 book is being read as plain MOBI.
        var unassembled: ?Diagnostic = null;
        // A combined file holds the book twice; the KF8 half is the better one.
        if (source == .mobi and format == .mobi) {
            var diag: Diagnostic = .{};
            if (kf8Half(gpa, &source.mobi, &diag)) |found| {
                if (found) |book| {
                    // Copied out first: the assignment overwrites it.
                    const mobi = source.mobi;
                    source = .{ .kf8 = .{ .mobi = mobi, .book = book } };
                }
            } else |err| switch (err) {
                error.OutOfMemory => {
                    source.mobi.deinit();
                    return error.OutOfMemory;
                },
                else => unassembled = diag,
            }
        }
        if (source == .mobi and format == .azw3) {
            var diag: Diagnostic = .{};
            if (kf8.read(gpa, &source.mobi, &diag)) |book| {
                // Copied out first: the assignment overwrites it.
                const mobi = source.mobi;
                source = .{ .kf8 = .{ .mobi = mobi, .book = book } };
            } else |err| switch (err) {
                error.OutOfMemory => {
                    source.mobi.deinit();
                    return error.OutOfMemory;
                },
                else => unassembled = diag,
            }
        }
        errdefer deinitSource(&source);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();

        var p: Publication = .{
            // Moved in last: the allocator points at the local until then.
            .arena = undefined,
            .format = format,
            .source = undefined,
            .metadata = .{},
            .resources = &.{},
            .sections = &.{},
            .toc = &.{},
            .page_list = &.{},
            .landmarks = &.{},
            .problem = unassembled,
        };
        var b: Builder = .{ .a = arena.allocator(), .gpa = gpa, .p = &p };
        // Building the model reads many files; the total stays bounded.
        if (archiveOf(&source)) |a| a.metered = true;
        switch (source) {
            .epub => |*e| try b.epub(e),
            .daisy => |*d| try b.daisyBook(d),
            .daisy3 => |*d| try b.daisy3Book(d),
            .mobi => |*m| try b.mobi(m),
            .kf8 => |*k| try b.kf8Book(k),
            .fb2 => |*f| try b.fb2Book(f),
            .comic => |*c| try b.comicBook(c),
        }
        if (archiveOf(&source)) |a| try a.seal();
        // The first section that shows each resource, for `resolve`.
        const section_of = try arena.allocator().alloc(?u32, p.resources.len);
        @memset(section_of, null);
        for (p.sections, 0..) |s, i| if (s.document) |d| {
            if (section_of[d] == null) section_of[d] = @intCast(i);
        };
        p.section_of = section_of;
        p.by_path = try PathIndex.build(arena.allocator(), p.resources);
        // One pass for every format, so that no string is forgotten.
        const clean_arena = arena.allocator();
        const description = try shown.clean(clean_arena, p.metadata.description, .many);
        p.metadata = try scrub(clean_arena, p.metadata);
        p.metadata.description = description;
        p.toc = try scrub(clean_arena, p.toc);
        p.page_list = try scrub(clean_arena, p.page_list);
        p.landmarks = try scrub(clean_arena, p.landmarks);
        p.nav_lists = try scrub(clean_arena, p.nav_lists);
        p.collections = try scrub(clean_arena, p.collections);
        p.arena = arena;
        p.source = source;
        return p;
    }

    /// What a reference in `resources[base]` (an `href` or `src`) leads to, the
    /// same way for every format. Null for a remote or `data:` URL, and for
    /// anything the publication does not have. The fragment is part of `href`
    /// and is returned as written, percent escapes included; the fragments of
    /// `toc`, `landmarks` and the like are decoded.
    pub fn resolve(p: *const Publication, base: u32, href_raw: []const u8) ?Target {
        if (base >= p.resources.len) return null;
        const href = mem.trim(u8, href_raw, " \t\r\n\x0c");
        const hash = mem.indexOfScalar(u8, href, '#');
        const fragment = if (hash) |h| href[h + 1 ..] else "";
        var index = base;
        if (hash != 0) {
            // Room for the decoded and the resolved path.
            var buffer: [8 * package.max_path_bytes]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
            const a = fixed.allocator();
            const from = p.resources[base].path;
            const dir = from[0 .. mem.lastIndexOfScalar(u8, from, '/') orelse 0];
            const location = package.resolveHref(a, dir, href) catch return null;
            if (location != .archive) return null;
            index = p.by_path.find(location.archive) orelse return null;
        }
        const section = p.section_of[index];
        return .{ .resource = index, .fragment = fragment, .section = section };
    }

    /// The XHTML or DTBook document `resources[resource]` as blocks with
    /// computed styles; see `blocks.zig`. The caller frees it with `deinit`.
    /// Like `read`, several threads may call it at once.
    pub fn blocks(p: *Publication, gpa: mem.Allocator, resource: u32, diag: ?*Diagnostic) Error!block_list.Blocks {
        return block_list.build(gpa, p, resource, diag);
    }

    /// The limits the publication was opened with.
    pub fn openLimits(p: *const Publication) Limits {
        return switch (p.source) {
            .epub => |e| e.archive.limits,
            .daisy => |d| d.archive.limits,
            .daisy3 => |d| d.archive.limits,
            .mobi => |m| m.limits,
            .kf8 => |k| k.mobi.limits,
            .fb2 => |f| f.limits,
            .comic => |c| c.limits(),
        };
    }

    /// The container of the formats that have one.
    pub fn containerArchive(p: *Publication) ?*zip.Archive {
        return archiveOf(&p.source);
    }

    fn archiveOf(source: *Source) ?*zip.Archive {
        return switch (source.*) {
            .epub => |*e| &e.archive,
            .daisy => |*d| &d.archive,
            .daisy3 => |*d| &d.archive,
            .comic => |*c| switch (c.container) {
                .zip => |*z| z,
                .rar, .sevenz, .tar => null,
            },
            .mobi, .kf8, .fb2 => null,
        };
    }

    /// The picture that is page `section` of a comic, or null.
    pub fn pageImage(p: *const Publication, section: u32) ?u32 {
        if (p.source != .comic or section >= p.sections.len) return null;
        // The pictures are the first resources, in reading order.
        return section;
    }

    pub fn deinit(p: *Publication) void {
        deinitSource(&p.source);
        p.arena.deinit();
        p.* = undefined;
    }

    /// The bytes of `resources[index]`, which the caller frees. EPUB font
    /// obfuscation is undone; a MOBI book's text is converted to XHTML, anew
    /// on each call.
    ///
    /// Several threads may call this on one publication at once, each with its
    /// own `diag`, and with an allocator that allows it if they share one.
    /// Each call is bounded by `Limits.max_entry_bytes`; there is no total, so
    /// reading again cannot run out.
    pub fn read(p: *Publication, gpa: mem.Allocator, index: u32, diag: ?*Diagnostic) Error![]u8 {
        if (index >= p.resources.len) {
            Diagnostic.report(diag, .zip_entry_not_found, "", null);
            return error.EntryNotFound;
        }
        switch (p.source) {
            // Resources are the parts, the style sheet, then the pictures.
            .fb2 => |*f| {
                if (index < f.parts.len) return gpa.dupe(u8, f.parts[index].bytes);
                if (index == f.parts.len) return gpa.dupe(u8, fb2.styleSheet());
                return f.picture(gpa, index - f.parts.len - 1, diag);
            },
            // The pictures, then the document that shows each.
            .comic => |*c| {
                if (index < c.pages.len) return c.picture(gpa, index, diag);
                return c.pageDocument(gpa, index - c.pages.len);
            },
            // Resources are the manifest, in order.
            .epub => |*e| return e.readItem(gpa, &e.package.items[index], diag),
            .daisy => |*d| return d.readResource(gpa, p.resources[index].path, diag),
            .daisy3 => |*d| return d.readItem(gpa, &d.package.items[index], diag),
            .kf8 => |*k| {
                // Resources are the parts, the other flows, then the embeds.
                const book = &k.book;
                var i: usize = index;
                if (i < book.parts.len) return gpa.dupe(u8, book.parts[i].bytes);
                i -= book.parts.len;
                if (i < book.flows.len) return gpa.dupe(u8, book.flows[i].bytes);
                const record = k.mobi.image(book.embeds[i - book.flows.len].number).?;
                if (mem.startsWith(u8, record, "FONT")) return kf8.font(gpa, record, k.mobi.limits, diag);
                return gpa.dupe(u8, record);
            },
            .mobi => |*m| {
                if (index < p.mobi_parts.len) return gpa.dupe(u8, p.mobi_parts[index]);
                // Not converted at open: say why.
                if (index == 0) {
                    var x = try m.xhtml(gpa, diag);
                    defer x.deinit();
                    return gpa.dupe(u8, x.bytes);
                }
                const number = std.fmt.parseInt(u32, p.resources[index].path[mobi_image_dir.len..], 10) catch unreachable;
                return gpa.dupe(u8, m.image(number).?);
            },
        }
    }
};

fn deinitSource(source: *Source) void {
    switch (source.*) {
        inline else => |*s| s.deinit(),
    }
}

/// The names the converted XHTML gives its pictures.
const mobi_image_dir = "images/";

const Builder = struct {
    a: mem.Allocator,
    gpa: mem.Allocator,
    p: *Publication,
    /// Resource index by path.
    paths: std.StringHashMapUnmanaged(u32) = .empty,
    /// First section that shows each resource.
    shown_in: []?u32 = &.{},
    /// Built when a path is not found exactly.
    loose: ?PathIndex = null,

    const OOM = mem.Allocator.Error;

    fn dupe(b: *Builder, s: []const u8) OOM![]const u8 {
        return b.a.dupe(u8, s);
    }

    /// The resource at `path`, if it is a picture.
    fn picture(b: *Builder, path: []const u8) ?u32 {
        const i = b.paths.get(path) orelse return null;
        return if (mem.startsWith(u8, b.p.resources[i].media_type, "image/")) i else null;
    }

    /// EPUB 3's `cover-image`, else EPUB 2's `<meta name="cover">` naming a
    /// manifest id, which is a convention rather than a rule.
    fn epubCover(b: *Builder, pkg: *const package.Package) void {
        const item = for (pkg.items) |*item| {
            if (item.hasProperty("cover-image")) break item;
        } else for (pkg.metas) |meta| {
            if (mem.eql(u8, meta.name, "cover")) break pkg.findItem(meta.content) orelse return;
        } else return;
        if (item.location == .archive) b.p.cover = b.picture(item.location.archive);
    }

    /// EXTH 201: the cover's position among the picture records, from 0.
    fn mobiCover(b: *Builder, m: *const Mobi) OOM!void {
        const record = m.exthRecord(201) orelse return;
        if (record.data.len != 4) return;
        const offset = mem.readInt(u32, record.data[0..4], .big);
        if (offset >= m.db.recordCount()) return;
        b.p.cover = b.picture(try std.fmt.allocPrint(b.a, mobi_image_dir ++ "{d}", .{offset + 1}));
    }

    fn setResources(b: *Builder, resources: []const Resource) OOM!void {
        b.p.resources = resources;
        for (resources, 0..) |r, i| {
            if (!r.local) continue;
            const slot = try b.paths.getOrPut(b.a, r.path);
            if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
        }
        b.shown_in = try b.a.alloc(?u32, resources.len);
        @memset(b.shown_in, null);
    }

    fn show(b: *Builder, resource: ?u32, section: usize) void {
        const r = resource orelse return;
        if (b.shown_in[r] == null) b.shown_in[r] = @intCast(section);
    }

    /// The target of a reference in the package or navigation. Its fragment is
    /// percent-decoded, so that it equals the `id` it names (RFC 3986 §2.1;
    /// fragments are UTF-8 in EPUB 3.3 §3.4.4 and HTML).
    fn target(b: *Builder, path: ?[]const u8, fragment: []const u8) OOM!?Target {
        const wanted = path orelse return null;
        const r = b.paths.get(wanted) orelse blk: {
            if (b.loose == null) b.loose = try PathIndex.build(b.a, b.p.resources);
            break :blk b.loose.?.find(wanted) orelse return null;
        };
        return .{ .resource = r, .fragment = try percentDecode(b.a, fragment), .section = b.shown_in[r] };
    }

    /// Records why something is missing; the first reason is kept.
    fn note(b: *Builder, diag: Diagnostic) void {
        if (b.p.problem == null) b.p.problem = diag;
    }

    // ------------------------------------------------------------ FictionBook

    fn fb2Book(b: *Builder, f: *const fb2.Book) OOM!void {
        const info = &f.info;
        const m = &b.p.metadata;
        if (info.title.len != 0) m.titles = try b.a.dupe([]const u8, &.{info.title});
        if (info.language.len != 0) m.languages = try b.a.dupe([]const u8, &.{info.language});
        const contributors = try b.a.alloc(Contributor, info.people.len);
        for (info.people, contributors) |person, *c| c.* = .{
            .name = person.name,
            .role = if (person.translator) "trl" else "aut",
            .file_as = person.file_as,
            .creator = !person.translator,
        };
        m.contributors = contributors;
        m.subjects = info.genres;
        m.description = info.description;
        m.date = info.date;
        m.publisher = info.publisher;
        m.identifier = info.identifier;
        m.series = info.series;
        m.series_number = info.series_number;

        const resources = try b.a.alloc(Resource, f.parts.len + 1 + f.pictures.len);
        for (f.parts, resources[0..f.parts.len]) |part, *r| r.* = .{ .path = part.name, .media_type = "application/xhtml+xml" };
        resources[f.parts.len] = .{ .path = fb2.style_path, .media_type = "text/css" };
        for (f.pictures, resources[f.parts.len + 1 ..]) |picture_, *r| r.* = .{ .path = picture_.name, .media_type = picture_.media_type };
        try b.setResources(resources);

        const sections = try b.a.alloc(Section, f.parts.len);
        for (f.parts, sections, 0..) |part, *s, i| {
            s.* = .{ .document = @intCast(i), .overlay = null, .linear = part.linear };
            b.show(s.document, i);
        }
        b.p.sections = sections;
        if (f.cover) |n| b.p.cover = b.picture(f.pictures[n].name);

        const flat = try b.a.alloc(Flat, f.toc.len);
        for (f.toc, flat) |e, *out| out.* = .{
            .node = .{ .label = e.label, .target = .{ .resource = e.part, .fragment = e.fragment, .section = e.part } },
            .parent = e.parent,
        };
        b.p.toc = try b.tree(flat);
    }

    // ------------------------------------------------------------ comics

    fn comicBook(b: *Builder, c: *const comic.Book) OOM!void {
        const info = &c.info;
        const m = &b.p.metadata;
        var title = info.title;
        if (title.len == 0 and info.series.len != 0) {
            title = if (info.number.len == 0) info.series else try std.fmt.allocPrint(b.a, "{s} #{s}", .{ info.series, info.number });
        }
        if (title.len != 0) m.titles = try b.a.dupe([]const u8, &.{title});
        if (info.language.len != 0) m.languages = try b.a.dupe([]const u8, &.{info.language});
        const contributors = try b.a.alloc(Contributor, info.credits.len);
        for (info.credits, contributors) |credit, *out| out.* = .{
            .name = credit.name,
            .role = credit.role,
            .file_as = "",
            .creator = mem.eql(u8, credit.role, "aut") or mem.eql(u8, credit.role, "art"),
        };
        m.contributors = contributors;
        m.subjects = info.genres;
        m.description = info.summary;
        m.date = info.date;
        m.publisher = info.publisher;
        m.identifier = info.identifier;
        m.series = info.series;
        m.series_number = info.number;
        m.right_to_left = info.right_to_left;
        if (c.problem) |d| b.note(d);

        const n = c.pages.len;
        const resources = try b.a.alloc(Resource, 2 * n);
        for (c.pages, resources[0..n]) |e, *r| r.* = .{ .path = e.name, .media_type = comic.imageType(e.name).? };
        for (resources[n..], 1..) |*r, number| r.* = .{
            .path = try std.fmt.allocPrint(b.a, "page{d:0>5}.xhtml", .{number}),
            .media_type = "application/xhtml+xml",
        };
        try b.setResources(resources);

        const sections = try b.a.alloc(Section, n);
        const page_list = try b.a.alloc(Node, n);
        for (sections, page_list, 0..) |*s, *page, i| {
            s.* = .{ .document = @intCast(n + i), .overlay = null };
            b.show(s.document, i);
            page.* = .{
                .label = try std.fmt.allocPrint(b.a, "{d}", .{i + 1}),
                .target = .{ .resource = @intCast(n + i), .fragment = "", .section = @intCast(i) },
            };
        }
        b.p.sections = sections;
        b.p.page_list = page_list;
        b.p.cover = info.cover orelse 0;

        // The contents: the bookmarks, or else the folders.
        var toc: std.ArrayList(Node) = .empty;
        for (info.bookmarks) |mark| {
            try toc.append(b.a, .{ .label = mark.label, .target = page_list[mark.page].target });
        }
        if (toc.items.len == 0) {
            var previous: []const u8 = "";
            for (c.pages, 0..) |e, i| {
                const folder = e.name[0 .. mem.lastIndexOfScalar(u8, e.name, '/') orelse 0];
                if (i != 0 and mem.eql(u8, folder, previous)) continue;
                previous = folder;
                // Pages in no folder are labelled by their file's name.
                const label = if (folder.len != 0) std.fs.path.basenamePosix(folder) else std.fs.path.stem(std.fs.path.basenamePosix(e.name));
                try toc.append(b.a, .{ .label = label, .target = page_list[i].target });
            }
            // One folder is no structure.
            if (toc.items.len < 2) toc.clearRetainingCapacity();
        }
        b.p.toc = toc.items;
    }

    // ------------------------------------------------------------ EPUB

    fn epub(b: *Builder, e: *Epub) Error!void {
        const pkg = &e.package;
        try b.epubMetadata(pkg);
        b.p.metadata.right_to_left = pkg.page_progression_direction == .rtl;

        const resources = try b.a.alloc(Resource, pkg.items.len);
        for (pkg.items, resources) |item, *r| r.* = .{
            .path = try b.dupe(switch (item.location) {
                .archive => |path| path,
                .remote, .invalid => item.href,
            }),
            .media_type = try b.dupe(item.media_type),
            .local = item.location == .archive,
        };
        try b.setResources(resources);

        // One section per spine entry, so the indexes match.
        const sections = try b.a.alloc(Section, pkg.spine.len);
        for (pkg.spine, sections, 0..) |ref, *s, i| {
            s.* = .{ .document = null, .overlay = null, .linear = ref.linear };
            const item = &pkg.items[ref.item orelse continue];
            s.document = indexOf(pkg, pkg.contentDocument(item) orelse item);
            if (item.media_overlay.len != 0) {
                if (pkg.findItem(item.media_overlay)) |o| s.overlay = indexOf(pkg, o);
            }
            b.show(s.document, i);
            b.show(ref.item, i);
        }
        b.p.sections = sections;

        var diag: Diagnostic = .{};
        b.epubCover(&e.package);
        var navigation: ?nav.Navigation = e.navigation(b.gpa, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                b.note(diag);
                // A navigation document that cannot be read: the NCX, if the
                // package has one, still gives a table of contents.
                var again: Diagnostic = .{};
                break :blk e.ncxNavigation(b.gpa, &again) catch |ncx_err| switch (ncx_err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
            },
        };
        if (navigation) |*n| {
            defer n.deinit();
            b.p.toc = try b.navNodes(n.toc);
            b.p.page_list = try b.navNodes(n.page_list);
            b.p.landmarks = try b.navNodes(n.landmarks);
            b.p.nav_lists = try b.navLists(n.nav_lists);
        }
        if (b.p.landmarks.len == 0) try b.guide(pkg);
        b.p.collections = try b.collections(pkg, pkg.collections);
    }

    fn collections(b: *Builder, pkg: *const package.Package, from: []const package.Collection) OOM![]const Collection {
        const out = try b.a.alloc(Collection, from.len);
        for (from, out) |c, *o| {
            var targets: std.ArrayList(Target) = .empty;
            for (c.links) |link| {
                const href = mem.trim(u8, link, " \t\r\n\x0c");
                const path: ?[]const u8 = switch (try package.resolveRef(b.a, pkg.path, href)) {
                    .archive => |p| p,
                    .remote, .invalid => null,
                };
                const hash = mem.indexOfScalar(u8, href, '#');
                if (try b.target(path, if (hash) |h| href[h + 1 ..] else "")) |t| try targets.append(b.a, t);
            }
            o.* = .{ .role = try b.dupe(c.role), .title = try b.dupe(c.title), .targets = targets.items, .children = try b.collections(pkg, c.children) };
        }
        return out;
    }

    fn indexOf(pkg: *const package.Package, item: *const package.Item) u32 {
        return @intCast(item - pkg.items.ptr);
    }

    fn navLists(b: *Builder, from: []const nav.NavList) OOM![]const NavList {
        const out = try b.a.alloc(NavList, from.len);
        for (from, out) |l, *o| o.* = .{ .kind = try b.dupe(l.kind), .label = try b.dupe(l.label), .targets = try b.navNodes(l.targets) };
        return out;
    }

    fn navNodes(b: *Builder, from: []const nav.Node) OOM![]const Node {
        const out = try b.a.alloc(Node, from.len);
        for (from, out) |n, *node| node.* = .{
            .label = try b.dupe(n.label),
            .target = try b.target(n.path, n.fragment),
            .children = try b.navNodes(n.children),
        };
        return out;
    }

    /// The EPUB 2 `guide`, used as landmarks.
    fn guide(b: *Builder, pkg: *const package.Package) OOM!void {
        const out = try b.a.alloc(Node, pkg.guide.len);
        for (pkg.guide, out) |ref, *node| {
            const href = mem.trim(u8, ref.href, " \t\r\n\x0c");
            const path: ?[]const u8 = switch (try package.resolveRef(b.a, pkg.path, href)) {
                .archive => |path| path,
                .remote, .invalid => null,
            };
            const hash = mem.indexOfScalar(u8, href, '#');
            node.* = .{
                .label = try b.dupe(if (ref.title.len != 0) ref.title else ref.type),
                .target = try b.target(path, if (hash) |h| href[h + 1 ..] else ""),
            };
        }
        b.p.landmarks = out;
    }

    fn epubMetadata(b: *Builder, pkg: *const package.Package) OOM!void {
        const m = &b.p.metadata;
        var titles: std.ArrayList([]const u8) = .empty;
        var languages: std.ArrayList([]const u8) = .empty;
        var subjects: std.ArrayList([]const u8) = .empty;
        var contributors: std.ArrayList(Contributor) = .empty;
        for (pkg.dc) |*e| {
            if (e.value.len == 0) continue;
            const creator = mem.eql(u8, e.term, "creator");
            if (mem.eql(u8, e.term, "title")) try titles.append(b.a, try b.dupe(e.value));
            if (mem.eql(u8, e.term, "language")) try languages.append(b.a, try b.dupe(e.value));
            if (mem.eql(u8, e.term, "subject")) try subjects.append(b.a, try b.dupe(e.value));
            if (creator or mem.eql(u8, e.term, "contributor")) try contributors.append(b.a, .{
                .name = try b.dupe(e.value),
                .role = try b.dupe(detailOf(pkg, e, "role")),
                .file_as = try b.dupe(detailOf(pkg, e, "file-as")),
                .creator = creator,
            });
        }
        m.titles = titles.items;
        m.languages = languages.items;
        m.subjects = subjects.items;
        m.contributors = contributors.items;
        if (pkg.uniqueIdentifier()) |id| m.identifier = try b.dupe(id.value);
        if (pkg.firstDc("publisher")) |e| m.publisher = try b.dupe(e.value);
        if (pkg.firstDc("date")) |e| m.date = try b.dupe(e.value);
        if (pkg.firstDc("description")) |e| m.description = try b.dupe(e.value);
        if (pkg.firstDc("rights")) |e| m.rights = try b.dupe(e.value);

        var claims: std.ArrayList(Claim) = .empty;
        for (std.enums.values(accessibility.Property)) |property| {
            var it = accessibility.values(pkg, property);
            while (it.next()) |value| try claims.append(b.a, .{ .property = property, .value = try b.dupe(value) });
        }
        m.accessibility = claims.items;

        // Media overlays name narrators and the total time (§9.3.5.2).
        const media = "http://www.idpf.org/epub/vocab/overlays/#";
        var narrators = pkg.statements(media, "narrator");
        while (narrators.next()) |name| try contributors.append(b.a, .{ .name = try b.dupe(name), .role = "nrt", .file_as = "", .creator = false });
        m.contributors = contributors.items;
        var durations = pkg.statements(media, "duration");
        if (durations.next()) |d| m.duration_us = smil.parseClock(d);
    }

    /// `role` or `file-as`: an EPUB 3 refinement, else the EPUB 2 attribute.
    fn detailOf(pkg: *const package.Package, e: *const package.DcElement, name: []const u8) []const u8 {
        if (pkg.refinement(e.id, name)) |meta| return meta.value;
        for (e.attrs) |attr| {
            const local = attr.name[if (mem.indexOfScalar(u8, attr.name, ':')) |i| i + 1 else 0..];
            if (mem.eql(u8, attr.uri, package.opf_ns) and mem.eql(u8, local, name)) return attr.value;
        }
        return "";
    }

    // ------------------------------------------------------ DAISY 2.02

    fn daisyBook(b: *Builder, book: *daisy.Book) Error!void {
        try b.daisyMetadata(&book.ncc);

        var resources: std.ArrayList(Resource) = .empty;
        for (book.archive.entries) |*entry| {
            if (entry.isDirectory()) continue;
            try resources.append(b.a, .{ .path = try b.dupe(entry.name), .media_type = mediaType(entry.name) });
        }
        try b.setResources(resources.items);

        // Reading order is the order of the SMIL files the NCC leads into.
        var smil_files: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        for (book.ncc.items) |item| {
            const r = try b.daisyResource(book, item.path) orelse continue;
            if (std.ascii.endsWithIgnoreCase(b.p.resources[r].path, ".smil")) try smil_files.put(b.a, r, {});
        }
        const sections = try b.a.alloc(Section, smil_files.count());
        for (smil_files.keys(), sections, 0..) |overlay, *s, i| {
            s.* = .{ .document = try b.textDocument(book, overlay), .overlay = overlay };
            b.show(overlay, i);
            b.show(s.document, i);
        }
        b.p.sections = sections;

        var headings: std.ArrayList(ncc.Item) = .empty;
        var pages: std.ArrayList(Node) = .empty;
        for (book.ncc.items) |item| switch (item.kind) {
            .heading => try headings.append(b.a, item),
            .page_front, .page_normal, .page_special => try pages.append(b.a, try b.daisyNode(book, item)),
            .other => {},
        };
        var next: usize = 0;
        b.p.toc = try b.headingTree(book, headings.items, &next, 0);
        b.p.page_list = pages.items;
    }

    fn daisyResource(b: *Builder, book: *daisy.Book, path: ?[]const u8) OOM!?u32 {
        const entry = try book.find(path orelse return null) orelse return null;
        return b.paths.get(entry.name);
    }

    /// The first text document a SMIL file names. The NCC does not count: an
    /// audio book without full text points its text at the NCC.
    fn textDocument(b: *Builder, book: *daisy.Book, overlay: u32) Error!?u32 {
        const path = b.p.resources[overlay].path;
        var diag: Diagnostic = .{};
        var timing = book.readSmil(b.gpa, path, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                b.note(diag);
                return null;
            },
        };
        defer timing.deinit();
        var scratch = std.heap.ArenaAllocator.init(b.gpa);
        defer scratch.deinit();
        for (timing.pars) |par| {
            if (par.text_src.len == 0) continue;
            _ = scratch.reset(.retain_capacity);
            const r = try b.daisyResource(book, try book.resolveFrom(scratch.allocator(), path, par.text_src)) orelse continue;
            if (!std.ascii.eqlIgnoreCase(b.p.resources[r].path, book.ncc_path)) return r;
        }
        return null;
    }

    fn daisyNode(b: *Builder, book: *daisy.Book, item: ncc.Item) OOM!Node {
        var t: ?Target = null;
        if (try b.daisyResource(book, item.path)) |r| {
            t = .{ .resource = r, .fragment = try b.dupe(item.fragment), .section = b.shown_in[r] };
        }
        return .{ .label = try b.dupe(item.label), .target = t };
    }

    /// Nests headings by level. Levels only increase going down, so the
    /// recursion is at most six deep.
    fn headingTree(b: *Builder, book: *daisy.Book, items: []const ncc.Item, next: *usize, above: u8) OOM![]const Node {
        var out: std.ArrayList(Node) = .empty;
        while (next.* < items.len and items[next.*].level > above) {
            const item = items[next.*];
            next.* += 1;
            var node = try b.daisyNode(book, item);
            node.children = try b.headingTree(book, items, next, item.level);
            try out.append(b.a, node);
        }
        return out.items;
    }

    fn daisyMetadata(b: *Builder, n: *const ncc.Ncc) OOM!void {
        const m = &b.p.metadata;
        var titles: std.ArrayList([]const u8) = .empty;
        var languages: std.ArrayList([]const u8) = .empty;
        var subjects: std.ArrayList([]const u8) = .empty;
        var contributors: std.ArrayList(Contributor) = .empty;
        for (n.meta) |meta| {
            if (meta.content.len == 0) continue;
            const is = std.ascii.eqlIgnoreCase;
            if (is(meta.name, "dc:title")) try titles.append(b.a, try b.dupe(meta.content));
            if (is(meta.name, "dc:language")) try languages.append(b.a, try b.dupe(meta.content));
            if (is(meta.name, "dc:subject")) try subjects.append(b.a, try b.dupe(meta.content));
            if (is(meta.name, "dc:creator")) try contributors.append(b.a, .{ .name = try b.dupe(meta.content), .role = "", .file_as = "", .creator = true });
            if (is(meta.name, "ncc:narrator")) try contributors.append(b.a, .{ .name = try b.dupe(meta.content), .role = "nrt", .file_as = "", .creator = false });
            const single: ?*[]const u8 = if (is(meta.name, "dc:identifier")) &m.identifier else if (is(meta.name, "dc:publisher")) &m.publisher else if (is(meta.name, "dc:date")) &m.date else if (is(meta.name, "dc:description")) &m.description else if (is(meta.name, "dc:rights")) &m.rights else null;
            if (single) |field| if (field.len == 0) {
                field.* = try b.dupe(meta.content);
            };
        }
        if (titles.items.len == 0 and n.title.len != 0) try titles.append(b.a, try b.dupe(n.title));
        m.titles = titles.items;
        m.languages = languages.items;
        m.subjects = subjects.items;
        m.contributors = contributors.items;
        if (n.metaValue("ncc:totalTime")) |t| m.duration_us = smil.parseClock(t);
    }

    // --------------------------------------------------------- DAISY 3

    fn daisy3Book(b: *Builder, book: *daisy3.Book) Error!void {
        const pkg = &book.package;
        try b.daisy3Metadata(pkg);

        // Resources are the manifest, in order.
        const resources = try b.a.alloc(Resource, pkg.items.len);
        for (pkg.items, resources) |item, *r| r.* = .{
            .path = try b.dupe(switch (item.location) {
                .archive => |path| path,
                .remote, .invalid => item.href,
            }),
            .media_type = try b.dupe(item.media_type),
            .local = item.location == .archive,
        };
        try b.setResources(resources);

        const sections = try b.a.alloc(Section, pkg.spine.len);
        // The spine may name one file many times.
        var seen: std.AutoHashMapUnmanaged(u32, ?u32) = .empty;
        defer seen.deinit(b.gpa);
        for (pkg.spine, sections, 0..) |found, *s, i| {
            s.* = .{ .document = null, .overlay = found };
            const index = found orelse continue;
            const slot = try seen.getOrPut(b.gpa, index);
            if (!slot.found_existing) {
                slot.value_ptr.* = null;
                const item = &pkg.items[index];
                var diag: Diagnostic = .{};
                if (book.readSmil(b.gpa, item, &diag)) |opened| {
                    var timing = opened;
                    defer timing.deinit();
                    slot.value_ptr.* = try b.firstText(item.location.archive, &timing);
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => b.note(diag),
                }
            }
            s.document = slot.value_ptr.*;
            b.show(s.overlay, i);
            b.show(s.document, i);
        }
        b.p.sections = sections;

        var diag: Diagnostic = .{};
        var navigation: ?nav.Navigation = book.navigation(b.gpa, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                b.note(diag);
                break :blk null;
            },
        };
        if (navigation) |*n| {
            defer n.deinit();
            b.p.toc = try b.navNodes(n.toc);
            b.p.page_list = try b.navNodes(n.page_list);
            b.p.nav_lists = try b.navLists(n.nav_lists);
        }
    }

    /// The first resource a SMIL file's text points into.
    fn firstText(b: *Builder, smil_path: []const u8, timing: *const smil.Smil) OOM!?u32 {
        const base = smil_path[0 .. mem.lastIndexOfScalar(u8, smil_path, '/') orelse 0];
        var buffer: [package.max_path_bytes]u8 = undefined;
        for (timing.pars) |par| {
            if (par.text_src.len == 0) continue;
            var fixed = std.heap.FixedBufferAllocator.init(&buffer);
            switch (try package.resolveHref(fixed.allocator(), base, par.text_src)) {
                .archive => |path| if (b.paths.get(path)) |r| return r,
                .remote, .invalid => {},
            }
        }
        return null;
    }

    fn daisy3Metadata(b: *Builder, pkg: *const daisy3.Package) OOM!void {
        const m = &b.p.metadata;
        var titles: std.ArrayList([]const u8) = .empty;
        var languages: std.ArrayList([]const u8) = .empty;
        var subjects: std.ArrayList([]const u8) = .empty;
        var contributors: std.ArrayList(Contributor) = .empty;
        for (pkg.dc) |e| {
            if (e.value.len == 0) continue;
            const creator = mem.eql(u8, e.term, "creator");
            if (mem.eql(u8, e.term, "title")) try titles.append(b.a, try b.dupe(e.value));
            if (mem.eql(u8, e.term, "language")) try languages.append(b.a, try b.dupe(e.value));
            if (mem.eql(u8, e.term, "subject")) try subjects.append(b.a, try b.dupe(e.value));
            if (creator or mem.eql(u8, e.term, "contributor")) try contributors.append(b.a, .{
                .name = try b.dupe(e.value),
                .role = try b.dupe(e.role),
                .file_as = try b.dupe(e.file_as),
                .creator = creator,
            });
            if (mem.eql(u8, e.term, "identifier") and mem.eql(u8, e.id, pkg.unique_identifier)) m.identifier = try b.dupe(e.value);
            const single: ?*[]const u8 = if (mem.eql(u8, e.term, "publisher")) &m.publisher else if (mem.eql(u8, e.term, "date")) &m.date else if (mem.eql(u8, e.term, "description")) &m.description else if (mem.eql(u8, e.term, "rights")) &m.rights else null;
            if (single) |field| if (field.len == 0) {
                field.* = try b.dupe(e.value);
            };
        }
        for (pkg.meta) |meta| {
            if (mem.eql(u8, meta.name, "dtb:narrator") and meta.content.len != 0)
                try contributors.append(b.a, .{ .name = try b.dupe(meta.content), .role = "nrt", .file_as = "", .creator = false });
        }
        if (pkg.metaValue("dtb:totalTime")) |t| m.duration_us = smil.parseClock(t);
        m.titles = titles.items;
        m.languages = languages.items;
        m.subjects = subjects.items;
        m.contributors = contributors.items;
    }

    // ------------------------------------------------------ MOBI, AZW3

    /// An entry of a flat table of contents that names its parent.
    const Flat = struct { node: Node, parent: ?u32 };

    /// Deeper entries are moved to the top, which bounds the recursion.
    const max_toc_depth = 32;

    /// Builds the tree. Entries are not always stored in reading order of
    /// parents and children, but a parent always precedes its children.
    fn tree(b: *Builder, flat: []const Flat) OOM![]const Node {
        const depth = try b.a.alloc(u32, flat.len);
        const children = try b.a.alloc(std.ArrayList(u32), flat.len);
        var roots: std.ArrayList(u32) = .empty;
        for (flat, depth, children, 0..) |f, *d, *c, i| {
            c.* = .empty;
            const parent: ?u32 = if (f.parent) |p| (if (p < i and depth[p] < max_toc_depth) p else null) else null;
            d.* = if (parent) |p| depth[p] + 1 else 0;
            if (parent) |p| try children[p].append(b.a, @intCast(i)) else try roots.append(b.a, @intCast(i));
        }
        return b.subtree(flat, children, roots.items);
    }

    fn subtree(b: *Builder, flat: []const Flat, children: []const std.ArrayList(u32), of: []const u32) OOM![]const Node {
        const out = try b.a.alloc(Node, of.len);
        for (of, out) |i, *node| {
            node.* = flat[i].node;
            node.children = try b.subtree(flat, children, children[i].items);
        }
        return out;
    }

    fn kf8Book(b: *Builder, k: *Kf8) OOM!void {
        try b.mobiMetadata(&k.mobi);
        const book = &k.book;
        var resources: std.ArrayList(Resource) = .empty;
        for ([_][]const kf8.File{ book.parts, book.flows }) |files| {
            for (files) |f| try resources.append(b.a, .{ .path = try b.dupe(f.name), .media_type = f.media_type });
        }
        for (book.embeds) |e| try resources.append(b.a, .{ .path = try b.dupe(e.name), .media_type = e.media_type });
        try b.setResources(resources.items);

        const sections = try b.a.alloc(Section, book.parts.len);
        for (sections, 0..) |*s, i| {
            s.* = .{ .document = @intCast(i), .overlay = null };
            b.show(s.document, i);
        }
        b.p.sections = sections;

        try b.mobiCover(&k.mobi);
        b.p.toc = try b.tree(try b.kf8Entries(book.toc));
        b.p.landmarks = try b.tree(try b.kf8Entries(book.landmarks));
        if (book.index_damaged) {
            var diag: Diagnostic = .{};
            Diagnostic.report(&diag, .mobi_index_invalid, "", null);
            b.note(diag);
        }
    }

    /// One copy of each distinct string, found by where it already is.
    fn shared(b: *Builder, copies: *std.AutoHashMapUnmanaged(usize, []const u8), s: []const u8) OOM![]const u8 {
        if (s.len == 0) return "";
        const slot = try copies.getOrPut(b.gpa, @intFromPtr(s.ptr));
        if (!slot.found_existing) slot.value_ptr.* = try b.dupe(s);
        return slot.value_ptr.*;
    }

    fn kf8Entries(b: *Builder, entries: []const kf8.Entry) OOM![]const Flat {
        var copies: std.AutoHashMapUnmanaged(usize, []const u8) = .empty;
        defer copies.deinit(b.gpa);
        const out = try b.a.alloc(Flat, entries.len);
        for (entries, out) |e, *f| {
            // Parts are the first resources and sections.
            const to: ?Target = if (e.place) |at| .{ .resource = at.part, .fragment = try b.dupe(at.fragment), .section = at.part } else null;
            f.* = .{ .node = .{ .label = try b.shared(&copies, e.label), .target = to }, .parent = e.parent };
        }
        return out;
    }

    fn mobiContents(b: *Builder, m: *const Mobi, cut: *const split.Split) OOM!void {
        var diag: Diagnostic = .{};
        const found = m.contents(b.gpa, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return b.note(diag),
        };
        var ncx = found orelse return;
        defer ncx.deinit();
        const flat = try b.a.alloc(Flat, ncx.entries.len);
        var labels: std.AutoHashMapUnmanaged(usize, []const u8) = .empty;
        defer labels.deinit(b.gpa);
        var budget: kf8.LabelBudget = .{};
        for (ncx.entries, flat) |e, *f| {
            var to: ?Target = null;
            if (e.get(1, 0)) |position| to = try b.filepos(cut, position);
            const label = ncx.string(e.get(3, 0) orelse std.math.maxInt(u32)) orelse "";
            var decoded: []const u8 = "";
            if (label.len != 0 and budget.allows(label.len)) {
                const slot = try labels.getOrPut(b.gpa, @intFromPtr(label.ptr));
                if (!slot.found_existing) slot.value_ptr.* = try b.decode(m, label);
                decoded = slot.value_ptr.*;
                budget.used += decoded.len;
            }
            f.* = .{ .node = .{ .label = decoded, .target = to }, .parent = e.get(21, 0) };
        }
        b.p.toc = try b.tree(flat);
        if (budget.cut) {
            var again: Diagnostic = .{};
            Diagnostic.report(&again, .mobi_index_invalid, "", null);
            b.note(again);
        }
    }

    fn mobi(b: *Builder, m: *Mobi) Error!void {
        try b.mobiMetadata(m);

        var diag: Diagnostic = .{};
        var converted: ?markup.Xhtml = m.xhtml(b.gpa, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                b.note(diag);
                break :blk null;
            },
        };
        defer if (converted) |*x| x.deinit();
        var cut: split.Split = .{ .parts = &.{}, .ids = .empty };
        if (converted) |x| cut = try split.split(b.a, x.bytes, split.target_bytes);
        b.p.mobi_parts = cut.parts;

        var resources: std.ArrayList(Resource) = .empty;
        // A book that cannot be converted keeps one document to ask about.
        const documents = @max(cut.parts.len, 1);
        for (0..documents) |i| try resources.append(b.a, .{ .path = try split.partName(b.a, i), .media_type = "application/xhtml+xml" });
        // Not the records of a KF8 half that this book failed to read.
        const media_end = m.mediaEnd();
        if (m.first_image_record != 0 and m.first_image_record < media_end) {
            const count: u32 = media_end - m.first_image_record;
            for (1..count + 1) |number| {
                // Other kinds of record follow the pictures.
                const media_type = markup.imageType(m.image(@intCast(number)) orelse continue) orelse continue;
                try resources.append(b.a, .{ .path = try std.fmt.allocPrint(b.a, mobi_image_dir ++ "{d}", .{number}), .media_type = media_type });
            }
        }
        try b.setResources(resources.items);
        const sections = try b.a.alloc(Section, documents);
        for (sections, 0..) |*s, i| {
            s.* = .{ .document = @intCast(i), .overlay = null };
            b.show(s.document, i);
        }
        b.p.sections = sections;
        try b.mobiCover(m);
        // KF8 positions mean something else; only a MOBI index applies here.
        if (m.version < 8) try b.mobiContents(m, &cut);

        const x = converted orelse return;
        var landmarks: std.ArrayList(Node) = .empty;
        for (x.guide) |ref| {
            const position = ref.filepos orelse continue;
            try landmarks.append(b.a, .{
                .label = try b.dupe(if (ref.title.len != 0) ref.title else ref.type),
                .target = try b.filepos(&cut, position),
            });
        }
        b.p.landmarks = landmarks.items;
    }

    /// The part that has the anchor for byte `position` of the text.
    fn filepos(b: *Builder, cut: *const split.Split, position: u32) OOM!Target {
        const id = try std.fmt.allocPrint(b.a, "filepos-{d}", .{position});
        const part = cut.ids.get(id) orelse 0;
        return .{ .resource = part, .fragment = id, .section = part };
    }

    fn mobiMetadata(b: *Builder, m: *const Mobi) OOM!void {
        const out = &b.p.metadata;
        var titles: std.ArrayList([]const u8) = .empty;
        var languages: std.ArrayList([]const u8) = .empty;
        var subjects: std.ArrayList([]const u8) = .empty;
        var contributors: std.ArrayList(Contributor) = .empty;
        var title = if (m.exthRecord(503)) |r| r.data else m.full_name;
        if (m.header_length == 0) {
            // No header to hold them; Mobipocket wrote them into the markup.
            const head = try m.headText(b.gpa);
            defer b.gpa.free(head);
            const cp1252 = m.encoding == .cp1252;
            if (element(head, "dc:title")) |found| {
                title = "";
                try titles.append(b.a, try markup.plainText(b.a, found, cp1252));
            }
            if (element(head, "dc:creator")) |found| try contributors.append(b.a, .{ .name = try markup.plainText(b.a, found, cp1252), .role = "", .file_as = "", .creator = true });
            if (element(head, "dc:language")) |found| try languages.append(b.a, try markup.plainText(b.a, found, cp1252));
            if (element(head, "dc:publisher")) |found| out.publisher = try markup.plainText(b.a, found, cp1252);
            if (element(head, "dc:date")) |found| out.date = try markup.plainText(b.a, found, cp1252);
        }
        if (title.len != 0) try titles.append(b.a, try b.decode(m, title));
        for (m.exth) |r| {
            if (r.data.len == 0) continue;
            switch (r.type) {
                100, 108 => try contributors.append(b.a, .{ .name = try b.decode(m, r.data), .role = "", .file_as = "", .creator = r.type == 100 }),
                101 => out.publisher = try b.decode(m, r.data),
                103 => out.description = try b.decode(m, r.data),
                104 => out.identifier = try b.decode(m, r.data),
                105 => try subjects.append(b.a, try b.decode(m, r.data)),
                106 => out.date = try b.decode(m, r.data),
                109 => out.rights = try b.decode(m, r.data),
                524 => try languages.append(b.a, try b.decode(m, r.data)),
                else => {},
            }
        }
        // Without an ISBN, Amazon's identifier.
        if (out.identifier.len == 0) {
            if (m.exthRecord(113)) |r| out.identifier = try b.decode(m, r.data);
        }
        out.titles = titles.items;
        out.languages = languages.items;
        out.subjects = subjects.items;
        out.contributors = contributors.items;
    }

    /// A header string in the book's encoding, as valid UTF-8.
    fn decode(b: *Builder, m: *const Mobi, bytes: []const u8) OOM![]const u8 {
        return markup.decodeString(b.a, bytes, m.encoding == .cp1252);
    }
};

/// The text of the first `<name ...>text</name>` in loose markup.
fn element(text: []const u8, name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (mem.indexOfScalarPos(u8, text, at, '<')) |open| {
        at = open + 1;
        if (!std.ascii.startsWithIgnoreCase(text[at..], name)) continue;
        const after = at + name.len;
        if (after >= text.len or (text[after] != '>' and !std.ascii.isWhitespace(text[after]))) continue;
        const start = (mem.indexOfScalarPos(u8, text, after, '>') orelse return null) + 1;
        const end = mem.indexOfScalarPos(u8, text, start, '<') orelse return null;
        const found = mem.trim(u8, text[start..end], " \t\r\n");
        return if (found.len == 0) null else found;
    }
    return null;
}

/// `value` with every string in it free of control characters. Recursion
/// follows the contents tree, which is at most `max_toc_depth` deep.
/// `s` with its `%XX` escapes decoded. If that is not valid UTF-8, or an
/// escape is incomplete, `s` itself: it is then not an escaped id.
fn percentDecode(a: mem.Allocator, s: []const u8) mem.Allocator.Error![]const u8 {
    if (mem.indexOfScalar(u8, s, '%') == null) return a.dupe(u8, s);
    const out = try a.alloc(u8, s.len);
    errdefer a.free(out);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%') {
            if (i + 2 >= s.len) return a.dupe(u8, s);
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch return a.dupe(u8, s);
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch return a.dupe(u8, s);
            out[n] = hi * 16 + lo;
            i += 3;
        } else {
            out[n] = s[i];
            i += 1;
        }
    }
    if (!std.unicode.utf8ValidateSlice(out[0..n])) return a.dupe(u8, s);
    return a.realloc(out, n) catch out[0..n];
}

fn scrub(a: mem.Allocator, value: anytype) mem.Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    // A fragment is compared with ids, which are as written.
    if (T == Target) return value;
    if (T == []const u8) return shown.clean(a, value, .one);
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            const out = try a.alloc(pointer.child, value.len);
            for (value, out) |v, *o| o.* = try scrub(a, v);
            return out;
        },
        .@"struct" => |info| {
            var out = value;
            inline for (info.field_names) |name| @field(out, name) = try scrub(a, @field(value, name));
            return out;
        },
        .optional => return if (value) |v| try scrub(a, v) else null,
        else => return value,
    }
}

/// DAISY has no manifest, so the type follows the file name.
fn mediaType(path: []const u8) []const u8 {
    const types = [_][2][]const u8{
        .{ ".html", "application/xhtml+xml" }, .{ ".htm", "application/xhtml+xml" },
        .{ ".smil", "application/smil" },      .{ ".css", "text/css" },
        .{ ".mp3", "audio/mpeg" },             .{ ".mp2", "audio/mpeg" },
        .{ ".wav", "audio/wav" },              .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },            .{ ".png", "image/png" },
        .{ ".gif", "image/gif" },
    };
    for (types) |t| if (std.ascii.endsWithIgnoreCase(path, t[0])) return t[1];
    return "";
}
