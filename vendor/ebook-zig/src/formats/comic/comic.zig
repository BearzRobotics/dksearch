// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Comic book archives: page pictures in a ZIP (`.cbz`), a RAR (`.cbr`, see
//! `rar.zig`), a 7z (`.cb7`, `sevenz.zig`) or a tar archive (`.cbt`,
//! `tar.zig`). There is no formal specification; pages are read in the order of their names, with numbers
//! compared as numbers, which is what comic readers do. Metadata comes from
//! `ComicInfo.xml` when there is one (schema 2.0,
//! github.com/anansi-project/comicinfo).

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const zip = @import("../../zip.zig");
const rar = @import("../../rar.zig");
const sevenz = @import("../../sevenz.zig");
const tar = @import("../../tar.zig");
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const package = @import("../epub/package.zig");

const OOM = mem.Allocator.Error;

/// The media type of a picture by its name, or null.
pub fn imageType(name: []const u8) ?[]const u8 {
    const types = [_][2][]const u8{
        .{ ".jpg", "image/jpeg" },  .{ ".jpeg", "image/jpeg" }, .{ ".png", "image/png" },
        .{ ".gif", "image/gif" },   .{ ".webp", "image/webp" }, .{ ".avif", "image/avif" },
        .{ ".bmp", "image/bmp" },   .{ ".jxl", "image/jxl" },   .{ ".tif", "image/tiff" },
        .{ ".tiff", "image/tiff" },
    };
    for (types) |t| if (std.ascii.endsWithIgnoreCase(name, t[0])) return t[1];
    return null;
}

/// `name`, or if a page has it already, the name with `~<index>` before its
/// extension (and a number after that, in the unlikely case that it is taken
/// too). The result is remembered in `taken`.
fn uniqueName(a: mem.Allocator, taken: *std.StringHashMapUnmanaged(void), name: []const u8, index: usize) OOM![]const u8 {
    var candidate = name;
    var attempt: u32 = 0;
    while (taken.contains(candidate)) : (attempt += 1) {
        const extension = std.fs.path.extension(name);
        const stem = name[0 .. name.len - extension.len];
        candidate = if (attempt == 0)
            try std.fmt.allocPrint(a, "{s}~{d}{s}", .{ stem, index, extension })
        else
            try std.fmt.allocPrint(a, "{s}~{d}-{d}{s}", .{ stem, index, attempt, extension });
    }
    try taken.put(a, candidate, {});
    return candidate;
}

/// Files that systems and tools leave in archives.
fn isClutter(name: []const u8) bool {
    if (mem.startsWith(u8, name, "__MACOSX/")) return true;
    const base = std.fs.path.basenamePosix(name);
    return mem.startsWith(u8, base, ".") or std.ascii.eqlIgnoreCase(base, "Thumbs.db") or std.ascii.eqlIgnoreCase(base, "desktop.ini");
}

/// Whether an archive that is nothing else looks like a comic: pictures, and
/// beside them only notes and metadata.
pub fn looksLike(archive: *const zip.Archive) bool {
    var pictures = false;
    for (archive.entries) |*e| {
        if (e.isDirectory() or isClutter(e.name)) continue;
        if (imageType(e.name) != null) {
            pictures = true;
            continue;
        }
        const beside = [_][]const u8{ ".xml", ".txt", ".nfo", ".sfv", ".md5", ".url" };
        for (beside) |ext| {
            if (std.ascii.endsWithIgnoreCase(e.name, ext)) break;
        } else return false;
    }
    return pictures;
}

/// Orders names with their numbers as numbers (`2` before `10`), ignoring
/// ASCII case, and a directory's files together.
pub fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            while (i < a.len and a[i] == '0') i += 1;
            while (j < b.len and b[j] == '0') j += 1;
            const from_a = i;
            const from_b = j;
            while (i < a.len and std.ascii.isDigit(a[i])) i += 1;
            while (j < b.len and std.ascii.isDigit(b[j])) j += 1;
            const x = a[from_a..i];
            const y = b[from_b..j];
            if (x.len != y.len) return std.math.order(x.len, y.len);
            const order = mem.order(u8, x, y);
            if (order != .eq) return order;
        } else {
            const x: u8 = if (a[i] == '/') 0 else std.ascii.toLower(a[i]);
            const y: u8 = if (b[j] == '/') 0 else std.ascii.toLower(b[j]);
            if (x != y) return std.math.order(x, y);
            i += 1;
            j += 1;
        }
    }
    const rest = std.math.order(a.len - i, b.len - j);
    // `a` and `a01` differ only in what was skipped.
    return if (rest != .eq) rest else mem.order(u8, a, b);
}

pub const Credit = struct {
    name: []const u8,
    /// MARC relator code.
    role: []const u8,
};

pub const Bookmark = struct {
    page: u32,
    label: []const u8,
};

pub const Info = struct {
    title: []const u8 = "",
    series: []const u8 = "",
    number: []const u8 = "",
    summary: []const u8 = "",
    publisher: []const u8 = "",
    language: []const u8 = "",
    date: []const u8 = "",
    identifier: []const u8 = "",
    credits: []const Credit = &.{},
    genres: []const []const u8 = &.{},
    bookmarks: []const Bookmark = &.{},
    /// `Manga` is `YesAndRightToLeft`.
    right_to_left: bool = false,
    /// The page marked `FrontCover`.
    cover: ?u32 = null,
};

pub const Container = union(enum) {
    zip: zip.Archive,
    rar: rar.Archive,
    sevenz: sevenz.Archive,
    tar: tar.Archive,

    fn deinit(c: *Container) void {
        switch (c.*) {
            inline else => |*a| a.deinit(),
        }
    }

    fn limits(c: *const Container) Limits {
        return switch (c.*) {
            inline else => |a| a.limits,
        };
    }

    fn count(c: *const Container) usize {
        return switch (c.*) {
            inline else => |a| a.entries.len,
        };
    }

    fn name(c: *const Container, index: usize) []const u8 {
        return switch (c.*) {
            inline else => |a| a.entries[index].name,
        };
    }

    /// The bytes of the entry at `index`, which the caller frees.
    fn read(c: *Container, gpa: mem.Allocator, index: u32, diag: ?*Diagnostic) Error![]u8 {
        return switch (c.*) {
            .zip => |*z| blk: {
                var entry = z.entries[index];
                // Nothing is written to disk, and the page has a safe name:
                // an odd one in the archive need not hide the picture.
                entry.name_problem = null;
                break :blk z.read(gpa, &entry, diag);
            },
            inline .rar, .sevenz, .tar => |*r| r.read(gpa, &r.entries[index], diag),
        };
    }
};

pub const Page = struct {
    name: []const u8,
    /// Which entry of the container holds the picture.
    index: u32,
};

pub const Book = struct {
    arena: std.heap.ArenaAllocator,
    container: Container,
    /// The pictures, in reading order.
    pages: []const Page,
    info: Info,
    /// Why `ComicInfo.xml` could not be read, or the archive not to its end.
    problem: ?Diagnostic,

    /// Takes ownership of `archive`, also when it fails.
    pub fn openArchive(gpa: mem.Allocator, archive: zip.Archive, diag: ?*Diagnostic) Error!Book {
        return open(gpa, .{ .zip = archive }, diag);
    }

    /// Takes ownership of `archive`, also when it fails.
    pub fn openSevenz(gpa: mem.Allocator, archive: sevenz.Archive, diag: ?*Diagnostic) Error!Book {
        return open(gpa, .{ .sevenz = archive }, diag);
    }

    /// Takes ownership of `archive`, also when it fails.
    pub fn openTar(gpa: mem.Allocator, archive: tar.Archive, diag: ?*Diagnostic) Error!Book {
        return open(gpa, .{ .tar = archive }, diag);
    }

    /// Takes ownership of `archive`, also when it fails.
    pub fn openRar(gpa: mem.Allocator, archive: rar.Archive, diag: ?*Diagnostic) Error!Book {
        return open(gpa, .{ .rar = archive }, diag);
    }

    fn open(gpa: mem.Allocator, container: Container, diag: ?*Diagnostic) Error!Book {
        var owned = container;
        errdefer owned.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var pages: std.ArrayList(Page) = .empty;
        // The names given to pages, which must stay one page each: a name that
        // is safe may be that of another entry, as `/1.jpg` and `1.jpg` are.
        var taken: std.StringHashMapUnmanaged(void) = .empty;
        var info_entry: ?Page = null;
        for (0..owned.count()) |index| {
            const raw = owned.name(index);
            // A ZIP also lists directories; the other readers leave them out.
            if (mem.endsWith(u8, raw, "/")) continue;
            const name = try zip.safeName(a, raw, index);
            if (isClutter(name)) continue;
            var found: Page = .{ .name = name, .index = @intCast(index) };
            if (std.ascii.eqlIgnoreCase(std.fs.path.basenamePosix(name), "ComicInfo.xml")) info_entry = found;
            if (imageType(name) == null) continue;
            found.name = try uniqueName(a, &taken, name, index);
            if (pages.items.len == owned.limits().max_package_entries) {
                Diagnostic.report(diag, .limit_package_entries, "", null);
                return error.LimitExceeded;
            }
            try pages.append(a, found);
        }
        if (pages.items.len == 0) {
            Diagnostic.report(diag, .comic_no_pages, "", null);
            return error.InvalidPublication;
        }
        mem.sort(Page, pages.items, {}, struct {
            fn before(_: void, x: Page, y: Page) bool {
                return naturalOrder(x.name, y.name) == .lt;
            }
        }.before);

        var info: Info = .{};
        var problem: ?Diagnostic = switch (owned) {
            .zip, .sevenz => null,
            inline .rar, .tar => |r| r.problem,
        };
        if (info_entry) |e| {
            var found: Diagnostic = .{};
            if (readInfo(gpa, a, &owned, e, pages.items.len, &found)) |read| {
                info = read;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => problem = found,
            }
        }
        return .{
            .container = owned,
            .pages = pages.items,
            .info = info,
            .problem = problem,
            // Copied last: it must hold everything allocated from it.
            .arena = arena,
        };
    }

    pub fn deinit(b: *Book) void {
        b.container.deinit();
        b.arena.deinit();
        b.* = undefined;
    }

    pub fn limits(b: *const Book) Limits {
        return b.container.limits();
    }

    /// The picture of page `page`, which the caller frees. Several threads may
    /// call this at once.
    pub fn picture(b: *Book, gpa: mem.Allocator, page: usize, diag: ?*Diagnostic) Error![]u8 {
        return b.container.read(gpa, b.pages[page].index, diag);
    }

    /// The document that shows page `index`; the caller frees it.
    pub fn pageDocument(b: *const Book, gpa: mem.Allocator, index: usize) OOM![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><div><img src=\"");
        // The name as a URL path.
        for (b.pages[index].name) |c| {
            if (std.ascii.isAlphanumeric(c) or mem.indexOfScalar(u8, "-._~/", c) != null) {
                try out.append(gpa, c);
            } else try out.print(gpa, "%{X:0>2}", .{c});
        }
        try out.print(gpa, "\" alt=\"{d}\"/></div></body></html>\n", .{index + 1});
        return out.toOwnedSlice(gpa);
    }
};

fn value(a: mem.Allocator, root: *const xmldoc.Element, name: []const u8) OOM![]const u8 {
    const el = root.child(name) orelse return "";
    return mem.trim(u8, try el.textContent(a), " \t\r\n");
}

fn readInfo(gpa: mem.Allocator, a: mem.Allocator, container: *Container, entry: Page, page_count: usize, diag: *Diagnostic) Error!Info {
    const bytes = try container.read(gpa, entry.index, diag);
    defer gpa.free(bytes);
    var doc = try xmldoc.parse(gpa, bytes, entry.name, container.limits(), diag);
    defer doc.deinit();
    const root = doc.root;

    var info: Info = .{
        .title = try value(a, root, "Title"),
        .series = try value(a, root, "Series"),
        .number = try value(a, root, "Number"),
        .summary = try value(a, root, "Summary"),
        .publisher = try value(a, root, "Publisher"),
        .language = try value(a, root, "LanguageISO"),
        .identifier = try value(a, root, "Web"),
        .right_to_left = mem.eql(u8, try value(a, root, "Manga"), "YesAndRightToLeft"),
    };
    if (std.fmt.parseInt(u16, try value(a, root, "Year"), 10)) |year| {
        const month = std.fmt.parseInt(u8, try value(a, root, "Month"), 10) catch 0;
        const day = std.fmt.parseInt(u8, try value(a, root, "Day"), 10) catch 0;
        info.date = if (month >= 1 and month <= 12 and day >= 1 and day <= 31)
            try std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, day })
        else if (month >= 1 and month <= 12)
            try std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}", .{ year, month })
        else
            try std.fmt.allocPrint(a, "{d:0>4}", .{year});
    } else |_| {}

    // Several names in one element are separated by commas.
    var credits: std.ArrayList(Credit) = .empty;
    const roles = [_][2][]const u8{
        .{ "Writer", "aut" },   .{ "Penciller", "art" }, .{ "Inker", "art" },
        .{ "Colorist", "clr" }, .{ "Letterer", "ctb" },  .{ "CoverArtist", "cov" },
        .{ "Editor", "edt" },
    };
    for (roles) |role| {
        var names = mem.splitScalar(u8, try value(a, root, role[0]), ',');
        while (names.next()) |raw| {
            const name = mem.trim(u8, raw, " \t\r\n");
            if (name.len != 0 and credits.items.len < 256) try credits.append(a, .{ .name = name, .role = role[1] });
        }
    }
    info.credits = credits.items;
    var genres: std.ArrayList([]const u8) = .empty;
    var parts = mem.splitScalar(u8, try value(a, root, "Genre"), ',');
    while (parts.next()) |raw| {
        const genre = mem.trim(u8, raw, " \t\r\n");
        if (genre.len != 0 and genres.items.len < 256) try genres.append(a, genre);
    }
    info.genres = genres.items;

    var bookmarks: std.ArrayList(Bookmark) = .empty;
    if (root.child("Pages")) |pages| {
        var it = pages.elements();
        while (it.next()) |page| {
            const n = std.fmt.parseInt(u32, page.attr("Image") orelse continue, 10) catch continue;
            if (n >= page_count) continue;
            var types = mem.tokenizeAny(u8, page.attr("Type") orelse "", " \t\r\n");
            while (types.next()) |t| {
                if (info.cover == null and mem.eql(u8, t, "FrontCover")) info.cover = n;
            }
            const label = page.attr("Bookmark") orelse "";
            if (label.len != 0 and bookmarks.items.len < page_count) try bookmarks.append(a, .{ .page = n, .label = try a.dupe(u8, label) });
        }
    }
    info.bookmarks = bookmarks.items;
    return info;
}

const testing = std.testing;

test "natural order" {
    const names = [_][]const u8{ "Page 1.jpg", "page 2.jpg", "page 10.jpg", "page 010a.jpg", "z/1.jpg", "z2/1.jpg" };
    for (names[0 .. names.len - 1], names[1..]) |a, b| {
        try testing.expectEqual(.lt, naturalOrder(a, b));
        try testing.expectEqual(.gt, naturalOrder(b, a));
    }
    try testing.expectEqual(.eq, naturalOrder("a1", "a1"));
}
