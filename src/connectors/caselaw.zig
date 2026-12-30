//! The case-law connector: indexes court decisions from a local mirror of the Harvard Caselaw Access Project
//! (static.case.law): a folder of reporters (`us/`, `mich/`), each a folder of volume zips holding, for each case,
//! `json/PPPP-NN.json` (citations, court, date) and `html/PPPP-NN.html` (the opinions). It never uses the network.
//!
//! One case is one document: Markdown with a heading for each opinion saying what it is (majority, dissent), so a
//! passage carries that, and `<!-- page N -->` marks where the printed reporter's page N begins, so a passage can
//! be cited to its page (docs/decisions/0083).
//!
//! The head matter (summary and headnotes) is written by the reporter's editors, not the court, and is headed so.
//!
//! Options:
//!   path        required: the folder of reporter folders
//!   reporters   optional: the reporter folders to read, "us, mich" (default: all)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const xml = @import("xmlzig");
const config = @import("../config.zig");
const api = @import("../connector.zig");
const doc = @import("../document.zig");
const ziparchive = @import("../ziparchive.zig");
const answer = @import("../answer.zig");

pub const kind = "caselaw";
const max_zip_entries = 100000;
const max_part_bytes = 16 * 1024 * 1024;
const allowed_options = [_][]const u8{ "path", "reporters" };

fn key(buf: []u8, source: config.Source, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "source[{s}].{s}", .{ source.name, name }) catch name;
}

/// A reporter folder's name: what CAP uses (`us`, `f-supp-2d`), and nothing that leaves the folder.
fn validSlug(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

pub fn validate(source: config.Source, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    for (source.options) |o| {
        for (allowed_options) |k| {
            if (std.mem.eql(u8, k, o.key)) break;
        } else {
            diag.set("", key(&kbuf, source, o.key), "unknown option for kind \"caselaw\"", .{});
            return error.UnknownKey;
        }
    }
    const path = source.option("path") orelse {
        diag.set("", key(&kbuf, source, "path"), "is required for kind \"caselaw\"", .{});
        return error.InvalidValue;
    };
    if (path != .string or path.string.len == 0) {
        diag.set("", key(&kbuf, source, "path"), "expected a folder", .{});
        return error.InvalidValue;
    }
    if (source.option("reporters")) |v| {
        const ok = v == .string and blk: {
            var names = reporterNames(v.string);
            var any = false;
            while (names.next()) |n| : (any = true) if (!validSlug(n)) break :blk false;
            break :blk any;
        };
        if (!ok) {
            diag.set("", key(&kbuf, source, "reporters"), "expected reporter folder names such as \"us, mich\"", .{});
            return error.InvalidValue;
        }
    }
}

fn reporterNames(list: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, list, ", ");
}

// ------------------------------------------------------------------ the text of a case

/// `text` without its `<img>` and `<br>` tags, which CAP leaves unclosed (scanned diagrams).
fn withoutVoidTags(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '<')) |open| {
        const rest = text[open..];
        const void_tag = std.mem.startsWith(u8, rest, "<img") or std.mem.startsWith(u8, rest, "<br");
        const end = if (void_tag) std.mem.indexOfScalarPos(u8, text, open, '>') else null;
        if (end) |e| {
            try out.appendSlice(arena, text[at..open]);
            try out.append(arena, ' ');
            at = e + 1;
        } else {
            try out.appendSlice(arena, text[at .. open + 1]);
            at = open + 1;
        }
    }
    try out.appendSlice(arena, text[at..]);
    return out.items;
}

/// Builds the Markdown of a case from the events of its HTML.
const Render = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,
    /// Footnotes of the opinion being read; written after it.
    notes: std.ArrayList(u8) = .empty,
    para: std.ArrayList(u8) = .empty,
    in_para: bool = false,
    in_note: bool = false,
    in_page_label: bool = false,
    head_open: bool = false,
    /// The heading of an opinion waits for its author's line.
    opinion: ?[]const u8 = null,
    in_author: bool = false,
    author: std.ArrayList(u8) = .empty,

    fn text(self: *Render, t: []const u8) Allocator.Error!void {
        if (self.in_page_label) return;
        if (self.in_author) try self.author.appendSlice(self.arena, t);
        if (!self.in_para) return;
        for (t) |c| {
            if (std.ascii.isWhitespace(c)) {
                if (self.para.items.len > 0 and self.para.items[self.para.items.len - 1] != ' ') try self.para.append(self.arena, ' ');
            } else try self.para.append(self.arena, c);
        }
    }

    fn endPara(self: *Render) Allocator.Error!void {
        const t = std.mem.trim(u8, self.para.items, " ");
        if (t.len > 0) {
            const to = if (self.in_note) &self.notes else &self.out;
            // A line that would read as a Markdown heading.
            if (t[0] == '#') try to.append(self.arena, '\\');
            try to.appendSlice(self.arena, t);
            try to.appendSlice(self.arena, "\n\n");
        }
        self.para.clearRetainingCapacity();
    }

    /// The printed page changes here: what came before stays on the page before.
    fn page(self: *Render, number: []const u8) Allocator.Error!void {
        const n = std.fmt.parseInt(u32, number, 10) catch return;
        if (self.in_note) return;
        if (self.in_para) try self.endPara();
        try self.out.print(self.arena, "<!-- page {d} -->\n\n", .{n});
    }

    fn openOpinion(self: *Render) Allocator.Error!void {
        const what = self.opinion orelse return;
        self.opinion = null;
        const by = std.mem.trim(u8, self.author.items, " \t\r\n:.,");
        try self.out.print(self.arena, "## {s}", .{opinionName(what)});
        if (by.len > 0 and by.len <= 120) {
            var words = std.mem.tokenizeAny(u8, by, " \t\r\n");
            var sep: []const u8 = " (";
            while (words.next()) |w| {
                try self.out.print(self.arena, "{s}{s}", .{ sep, w });
                sep = " ";
            }
            try self.out.append(self.arena, ')');
        }
        try self.out.appendSlice(self.arena, "\n\n");
        self.author.clearRetainingCapacity();
    }

    fn closeOpinion(self: *Render) Allocator.Error!void {
        try self.openOpinion();
        if (self.notes.items.len == 0) return;
        // Their printed pages are not marked: no page rather than a wrong one.
        try self.out.appendSlice(self.arena, "<!-- page 0 -->\n\n### Footnotes\n\n");
        try self.out.appendSlice(self.arena, self.notes.items);
        self.notes.clearRetainingCapacity();
    }
};

fn opinionName(kind_of: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "majority", "Majority opinion" },
        .{ "dissent", "Dissent: not the holding of the court" },
        .{ "concurrence", "Concurrence: a separate opinion" },
        .{ "concurring-in-part-and-dissenting-in-part", "Concurring in part and dissenting in part: a separate opinion" },
        .{ "rehearing", "Opinion on rehearing" },
    };
    for (names) |n| if (std.mem.eql(u8, kind_of, n[0])) return n[1];
    return "Opinion";
}

fn attribute(list: []const xml.Attribute, name: []const u8) ?[]const u8 {
    for (list) |a| if (std.mem.eql(u8, a.name.qualified, name)) return a.value;
    return null;
}

/// The Markdown of the opinions (and head matter) in a case's HTML; null if it cannot be read.
pub fn caseBody(arena: Allocator, html: []const u8) Allocator.Error!?[]const u8 {
    const clean = try withoutVoidTags(arena, html);
    var src: std.Io.Reader = .fixed(clean);
    var rd = xml.Reader.init(arena, &src, .{ .doctype = .reject, .max_token_bytes = 4 * 1024 * 1024 }, null);
    defer rd.deinit();
    var r: Render = .{ .arena = arena };
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
        switch (ev) {
            .start_element => |s| {
                const name = s.name.qualified;
                const class = attribute(s.attributes, "class") orelse "";
                if (std.mem.eql(u8, class, "head-matter")) {
                    r.head_open = true;
                    try r.out.appendSlice(arena, "## Head matter (the editors' words, not the court's)\n\n");
                } else if (std.mem.eql(u8, name, "article")) {
                    r.opinion = try arena.dupe(u8, attribute(s.attributes, "data-type") orelse "");
                    r.author.clearRetainingCapacity();
                } else if (std.mem.eql(u8, name, "aside")) {
                    r.in_note = true;
                } else if (std.mem.eql(u8, class, "page-label")) {
                    // Only the first reporter's pages (`data-citation-index="1"` is the official one).
                    if (std.mem.eql(u8, attribute(s.attributes, "data-citation-index") orelse "1", "1")) try r.page(attribute(s.attributes, "data-label") orelse "");
                    r.in_page_label = true;
                } else if (std.mem.eql(u8, name, "p") or std.mem.eql(u8, name, "h4") or std.mem.eql(u8, name, "blockquote")) {
                    if (std.mem.eql(u8, class, "author") and r.opinion != null) {
                        r.in_author = true;
                    } else {
                        try r.openOpinion();
                        r.in_para = true;
                    }
                }
            },
            .end_element => |e| {
                const name = e.name.qualified;
                if (std.mem.eql(u8, name, "a")) {
                    r.in_page_label = false;
                } else if (std.mem.eql(u8, name, "p") or std.mem.eql(u8, name, "h4") or std.mem.eql(u8, name, "blockquote")) {
                    if (r.in_author) {
                        r.in_author = false;
                        try r.openOpinion();
                    } else {
                        try r.endPara();
                        r.in_para = false;
                    }
                } else if (std.mem.eql(u8, name, "aside")) {
                    r.in_note = false;
                } else if (std.mem.eql(u8, name, "article")) {
                    try r.closeOpinion();
                }
            },
            .text => |t| try r.text(t),
            .end_of_document => break,
            else => {},
        }
    }
    return r.out.items;
}

const Cite = struct { type: []const u8 = "", cite: []const u8 };
const Meta = struct {
    name_abbreviation: []const u8 = "",
    name: []const u8 = "",
    decision_date: []const u8 = "",
    docket_number: []const u8 = "",
    first_page: []const u8 = "",
    citations: []const Cite = &.{},
    court: struct { name: []const u8 = "", name_abbreviation: []const u8 = "" } = .{},
};

/// Seconds since 1970 of `YYYY[-MM[-DD]]`; null if it is not one.
pub fn dateOf(s: []const u8) ?i64 {
    var parts = std.mem.splitScalar(u8, s, '-');
    const y = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    const m = std.fmt.parseInt(i64, parts.next() orelse "1", 10) catch return null;
    const d = std.fmt.parseInt(i64, parts.next() orelse "1", 10) catch return null;
    if (y < 1500 or y > 3000 or m < 1 or m > 12 or d < 1 or d > 31) return null;
    // Days from the civil date (Howard Hinnant's method).
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return (era * 146097 + doe - 719468) * 86400;
}

const Case = struct { title: []const u8, text: []const u8, extra: []const doc.Extra, date: ?i64 };

const one_line_order_words = 200;

/// How many words are the court's own (not a dissent, a separate opinion or the editors'), up to the limit.
fn courtWords(body: []const u8) usize {
    var count: usize = 0;
    var theirs = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "## ")) {
            theirs = switch (answer.standing(line)) {
                .dissent, .concurrence, .headnotes => false,
                .majority, .other => true,
            };
        } else if (theirs and !std.mem.startsWith(u8, line, "#") and !std.mem.startsWith(u8, line, "<!--")) {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            while (count < one_line_order_words and words.next() != null) count += 1;
        }
    }
    return count;
}

/// "Michigan Court of Appeals" as `michigan-court-of-appeals`, for `tag:`.
fn courtTag(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try out.append(arena, std.ascii.toLower(ch));
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '-') try out.append(arena, '-');
    }
    return std.mem.trimEnd(u8, out.items, "-");
}

/// The document made of a case's two parts; null if either cannot be read.
pub fn renderCase(arena: Allocator, json: []const u8, html: []const u8) Allocator.Error!?Case {
    const meta = std.json.parseFromSliceLeaky(Meta, arena, json, .{ .ignore_unknown_fields = true }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const body = try caseBody(arena, html) orelse return null;
    const short = if (meta.name_abbreviation.len > 0) meta.name_abbreviation else meta.name;
    if (short.len == 0) return null;
    var official: []const u8 = "";
    var all: std.ArrayList(u8) = .empty;
    for (meta.citations) |c| {
        // Database vendors' numbers are not citations anyone can look up in a book.
        if (std.mem.eql(u8, c.type, "vendor")) continue;
        if (official.len == 0 or std.mem.eql(u8, c.type, "official")) official = c.cite;
        if (all.items.len > 0) try all.appendSlice(arena, "; ");
        try all.appendSlice(arena, c.cite);
    }
    const year = meta.decision_date[0..@min(4, meta.decision_date.len)];
    const title = try std.fmt.allocPrint(arena, "{s}, {s} ({s})", .{ short, official, year });
    // The court heads the text, so that every passage says which court it is from.
    const head = if (meta.court.name.len > 0) meta.court.name else title;
    var text: std.ArrayList(u8) = .empty;
    // The first printed page, before anything, so that no part of the case is given another.
    try text.print(arena, "<!-- page {d} -->\n\n", .{std.fmt.parseInt(u32, meta.first_page, 10) catch 0});
    try text.print(arena, "# {s}\n\n{s}, {s}. {s}. Decided {s}. {s}\n\n", .{ head, short, all.items, meta.court.name, meta.decision_date, meta.docket_number });
    try text.appendSlice(arena, body);
    var tags: std.ArrayList(doc.Extra) = .empty;
    try tags.appendSlice(arena, &.{ .{ .key = "citation", .value = official }, .{ .key = "court", .value = meta.court.name } });
    if (meta.court.name.len > 0) try tags.append(arena, .{ .key = "tag", .value = try courtTag(arena, meta.court.name) });
    // A denial of review and the like: a line or two that decides nothing a search is after.
    const count = courtWords(body);
    if (count < one_line_order_words) try tags.append(arena, .{ .key = "tag", .value = "one-line-order" });
    try tags.append(arena, .{ .key = "tag", .value = "material-case-law" });
    return .{ .title = title, .text = text.items, .extra = tags.items, .date = dateOf(meta.decision_date) };
}

// ------------------------------------------------------------------ the run

const Volume = struct { reporter: []const u8, file: []const u8 };

fn volumeLess(_: void, a: Volume, b: Volume) bool {
    return switch (std.mem.order(u8, a.reporter, b.reporter)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.order(u8, a.file, b.file) == .lt,
    };
}

pub const CaselawConnector = struct {
    gpa: Allocator,
    io: Io,
    name: []const u8,
    path: []const u8,
    /// The folder names as written ("us, mich"); null: every folder under `path`.
    reporters: ?[]const u8,
    checkpoint_buf: [256]u8 = undefined,

    pub fn init(gpa: Allocator, io: Io, source: config.Source) Allocator.Error!CaselawConnector {
        const name = try gpa.dupe(u8, source.name);
        errdefer gpa.free(name);
        const path = try gpa.dupe(u8, source.optionString("path").?);
        errdefer gpa.free(path);
        const reporters = if (source.optionString("reporters")) |r| try gpa.dupe(u8, r) else null;
        return .{ .gpa = gpa, .io = io, .name = name, .path = path, .reporters = reporters };
    }

    pub fn deinit(self: *CaselawConnector) void {
        self.gpa.free(self.name);
        self.gpa.free(self.path);
        if (self.reporters) |list| self.gpa.free(list);
        self.* = undefined;
    }

    pub fn connector(self: *CaselawConnector) api.Connector {
        return .{ .ptr = self, .vtable = &.{ .info = info, .run = run } };
    }

    fn info(_: *anyopaque) api.Info {
        return .{ .kind = kind, .requires_network = false, .resumable = true };
    }

    /// Every volume zip, in the order it is read.
    fn volumes(self: *CaselawConnector, arena: Allocator, root: Io.Dir) !std.ArrayList(Volume) {
        var reporters: std.ArrayList([]const u8) = .empty;
        if (self.reporters) |list| {
            var names = reporterNames(list);
            while (names.next()) |n| try reporters.append(arena, n);
        } else {
            var it = root.iterate();
            while (try it.next(self.io)) |e| if (e.kind == .directory and validSlug(e.name)) try reporters.append(arena, try arena.dupe(u8, e.name));
        }
        var out: std.ArrayList(Volume) = .empty;
        for (reporters.items) |reporter| {
            var dir = root.openDir(self.io, reporter, .{ .iterate = true }) catch continue;
            defer dir.close(self.io);
            var it = dir.iterate();
            while (try it.next(self.io)) |e| if (e.kind == .file and std.mem.endsWith(u8, e.name, ".zip")) {
                try out.append(arena, .{ .reporter = reporter, .file = try arena.dupe(u8, e.name) });
            };
        }
        std.mem.sort(Volume, out.items, {}, volumeLess);
        return out;
    }

    fn run(ptr: *anyopaque, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8) api.RunError!api.Outcome {
        const self: *CaselawConnector = @ptrCast(@alignCast(ptr));
        var run_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer run_arena.deinit();
        const a = run_arena.allocator();
        var root = Io.Dir.cwd().openDir(self.io, self.path, .{ .iterate = true }) catch return error.InvalidSource;
        defer root.close(self.io);
        var abs_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const abs = abs_buf[0 .. root.realPath(self.io, &abs_buf) catch return error.InvalidSource];
        const list = self.volumes(a, root) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidSource;
        var volume_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer volume_arena.deinit();
        var case_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer case_arena.deinit();

        // The last volume finished, as "reporter/file.zip".
        var done: ?[]const u8 = if (resume_from) |r| try a.dupe(u8, r) else null;
        for (list.items, 0..) |v, i| {
            control.setProgress(i, list.items.len);
            if (resume_from) |r| {
                var parts = std.mem.splitScalar(u8, r, '/');
                const last: Volume = .{ .reporter = parts.first(), .file = parts.rest() };
                if (!volumeLess({}, last, v)) continue;
            }
            if (control.isCancelled()) return .{ .interrupted = true, .checkpoint = done };
            _ = volume_arena.reset(.retain_capacity);
            const va = volume_arena.allocator();
            const rel = try std.fmt.allocPrint(va, "{s}/{s}", .{ v.reporter, v.file });
            const file = root.openFile(self.io, rel, .{}) catch {
                control.rejectAt(.unreadable, rel);
                continue;
            };
            defer file.close(self.io);
            var zip: ziparchive.Archive = undefined;
            zip.openUpTo(va, self.io, file, max_zip_entries) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                control.rejectAt(.unreadable, rel);
                continue;
            };
            var parts: std.StringHashMapUnmanaged(usize) = .empty;
            for (zip.entries, 0..) |entry, n| try parts.put(va, entry.name, n);
            for (zip.entries) |entry| {
                if (!std.mem.startsWith(u8, entry.name, "json/") or !std.mem.endsWith(u8, entry.name, ".json")) continue;
                if (control.isCancelled()) return .{ .interrupted = true, .checkpoint = done };
                _ = case_arena.reset(.retain_capacity);
                const ca = case_arena.allocator();
                const number = entry.name["json/".len .. entry.name.len - ".json".len];
                const what = try std.fmt.allocPrint(ca, "{s}#{s}", .{ rel, number });
                const html_at = parts.get(try std.fmt.allocPrint(ca, "html/{s}.html", .{number})) orelse {
                    control.rejectAt(.unreadable, what);
                    continue;
                };
                const json = zip.readEntry(ca, entry, max_part_bytes) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    control.rejectAt(.unreadable, what);
                    continue;
                };
                const html = zip.readEntry(ca, zip.entries[html_at], max_part_bytes) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    control.rejectAt(.unreadable, what);
                    continue;
                };
                const case = try renderCase(ca, json, html) orelse {
                    control.rejectAt(.unreadable, what);
                    continue;
                };
                const volume = v.file[0 .. v.file.len - ".zip".len];
                const id = try std.fmt.allocPrint(ca, "{s}/{s}/{s}", .{ v.reporter, volume, number });
                var url: std.Io.Writer.Allocating = .init(ca);
                url.writer.writeAll("file://") catch return error.OutOfMemory;
                std.Uri.Component.percentEncode(&url.writer, abs, pathChar) catch return error.OutOfMemory;
                url.writer.print("/{s}/{s}.zip/{s}.html", .{ v.reporter, volume, number }) catch return error.OutOfMemory;
                sink.submit(.{
                    .connector = self.name,
                    .source_id = id,
                    .source_dataset = "Caselaw Access Project",
                    .canonical_url = url.written(),
                    .title = case.title,
                    .text = case.text,
                    .language = "en",
                    .content_type = "text/markdown",
                    .published_at = case.date,
                    .extra = case.extra,
                }) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Stopped => return .{ .interrupted = true, .checkpoint = done },
                    error.Rejected => continue,
                };
                _ = control.submitted.fetchAdd(1, .monotonic);
            }
            done = std.fmt.bufPrint(&self.checkpoint_buf, "{s}", .{rel}) catch null;
            if (done) |d| sink.checkpoint(d) catch return .{ .interrupted = true, .checkpoint = done };
        }
        control.setProgress(list.items.len, list.items.len);
        return .{};
    }
};

fn pathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-_.~", c) != null;
}

const testing = std.testing;

test "a case becomes text that keeps who wrote what and on which page" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const json =
        \\{"name_abbreviation":"Doe v. Roe","decision_date":"1970-01-02","first_page":"37","docket_number":"No. 1",
        \\"citations":[{"type":"official","cite":"1 U.S. 37"},{"type":"vendor","cite":"LEXIS 9"}],
        \\"court":{"name":"Supreme Court"},"cites_to":[]}
    ;
    const html =
        \\<section class="casebody"><section class="head-matter"><h4 class="parties">DOE v. ROE</h4></section>
        \\<article class="opinion" data-type="majority"><p class="author">Smith, J.</p>
        \\<p>The rule is <em>clear</em> and<a class="page-label" data-citation-index="1" data-label="38">*38</a> settled.<a class="footnotemark">1</a></p>
        \\<p><img src="data:x"></p><aside class="footnote"><p>A note.</p></aside></article>
        \\<article class="opinion" data-type="dissent"><p>I disagree.</p></article></section>
    ;
    const got = (try renderCase(a, json, html)).?;
    try testing.expectEqualStrings("Doe v. Roe, 1 U.S. 37 (1970)", got.title);
    try testing.expectEqual(@as(?i64, 86400), got.date);
    try testing.expectEqualStrings(
        "<!-- page 37 -->\n\n# Supreme Court\n\nDoe v. Roe, 1 U.S. 37. Supreme Court. Decided 1970-01-02. No. 1\n\n" ++
            "## Head matter (the editors' words, not the court's)\n\nDOE v. ROE\n\n## Majority opinion (Smith, J)\n\nThe rule is clear and\n\n<!-- page 38 -->\n\n" ++
            "settled.1\n\n<!-- page 0 -->\n\n### Footnotes\n\nA note.\n\n## Dissent: not the holding of the court\n\nI disagree.\n\n",
        got.text,
    );
    try testing.expectEqualStrings("supreme-court", got.extra[2].value);
    try testing.expectEqualStrings("one-line-order", got.extra[3].value);
    // A dissent's length does not make a one-line order a decision.
    try testing.expectEqual(@as(usize, 2), courtWords("## Majority opinion\n\nPetition denied.\n\n## Dissent: not the holding of the court\n\nmany more words here\n"));
    try testing.expect((try renderCase(a, json, "<p>broken")) == null);
}
