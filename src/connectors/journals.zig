//! Published journals as their publishers give them out (docs/decisions/0135): PubMed's files of citations and
//! abstracts, and full articles in JATS, many to a gzip file (Europe PMC) or one to an entry of a zip (PLOS).
//!
//! Files are read in the order of their names, streamed, one record at a time. A later record of the same article
//! replaces the earlier one, and PubMed's update files remove the citations they list as deleted.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const api = @import("../connector.zig");
const config = @import("../config.zig");
const doc = @import("../document.zig");
const ziparchive = @import("../ziparchive.zig");
const caselaw = @import("caselaw.zig");
const xml = @import("xmlzig");

pub const kind = "journals";

/// Most text kept of one article.
const max_text = 2 * 1024 * 1024;
const max_article_bytes = 32 * 1024 * 1024;
const max_zip_entries = 2_000_000;
const checkpoint_every = 1000;

pub fn validate(source: config.Source, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    for (source.options) |o| if (!std.mem.eql(u8, o.key, "path")) {
        diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].{s}", .{ source.name, o.key }) catch o.key, "unknown option for kind \"journals\"", .{});
        return error.UnknownKey;
    };
    const path = source.option("path");
    if (path == null or path.? != .string or path.?.string.len == 0) {
        diag.set("", std.fmt.bufPrint(&kbuf, "source[{s}].path", .{source.name}) catch "path", "is required for kind \"journals\": a folder", .{});
        return error.InvalidValue;
    }
}

/// What is being gathered of the article in hand.
const Record = struct {
    pmid: std.ArrayList(u8) = .empty,
    pmcid: std.ArrayList(u8) = .empty,
    doi: std.ArrayList(u8) = .empty,
    title: std.ArrayList(u8) = .empty,
    journal: std.ArrayList(u8) = .empty,
    abstract: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    authors: std.ArrayList(u8) = .empty,
    types: std.ArrayList(u8) = .empty,
    subjects: std.ArrayList(u8) = .empty,
    license: std.ArrayList(u8) = .empty,
    language: std.ArrayList(u8) = .empty,
    year: std.ArrayList(u8) = .empty,
    month: std.ArrayList(u8) = .empty,
    day: std.ArrayList(u8) = .empty,
    surname: std.ArrayList(u8) = .empty,
    given: std.ArrayList(u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    retracted: bool = false,
    concern: bool = false,

    fn reset(self: *Record) void {
        inline for (@typeInfo(Record).@"struct".field_names) |name| {
            if (@TypeOf(@field(self, name)) == bool) @field(self, name) = false else @field(self, name).clearRetainingCapacity();
        }
    }
};

const Field = enum { pmid, pmcid, doi, title, journal, abstract, abstract_part, body, type, subject, license, language, year, month, day, surname, given, collective, deleted };

const Attrs = []const xml.Attribute;

fn attribute(list: Attrs, name: []const u8) []const u8 {
    for (list) |a| if (std.mem.eql(u8, a.name.qualified, name)) return a.value;
    return "";
}

/// The names of the open elements, the innermost last. Names longer than the room are cut.
const Path = struct {
    names: [64][40]u8 = undefined,
    lens: [64]u8 = undefined,
    depth: usize = 0,

    fn push(self: *Path, name: []const u8) void {
        if (self.depth < self.names.len) {
            const n = @min(name.len, self.names[0].len);
            @memcpy(self.names[self.depth][0..n], name[0..n]);
            self.lens[self.depth] = @intCast(n);
        }
        self.depth += 1;
    }

    /// The name `up` levels above the innermost (0 is the innermost).
    fn at(self: *const Path, up: usize) []const u8 {
        if (up >= self.depth or self.depth - 1 - up >= self.names.len) return "";
        const i = self.depth - 1 - up;
        return self.names[i][0..self.lens[i]];
    }

    fn is(self: *const Path, up: usize, name: []const u8) bool {
        return std.mem.eql(u8, self.at(up), name);
    }
};

pub const Event = union(enum) {
    /// A finished record; its fields are only good until the next call.
    article: *const Record,
    deleted: []const u8,
};

/// Reads records out of one XML stream.
pub const Parser = struct {
    arena: Allocator,
    path: Path = .{},
    record: Record = .{},
    /// The depth of the article being read; 0 when between articles.
    inside: usize = 0,
    pubmed: bool = false,
    field: ?Field = null,
    field_depth: usize = 0,
    skip_depth: usize = 0,
    author: bool = true,
    dated: bool = false,

    fn list(self: *Parser, f: Field) *std.ArrayList(u8) {
        const r = &self.record;
        return switch (f) {
            .pmid => &r.pmid,
            .pmcid => &r.pmcid,
            .doi => &r.doi,
            .title => &r.title,
            .journal => &r.journal,
            .abstract, .abstract_part => &r.abstract,
            .body => &r.body,
            .type => &r.types,
            .subject => &r.subjects,
            .license => &r.license,
            .language => &r.language,
            .year => &r.year,
            .month => &r.month,
            .day => &r.day,
            .surname => &r.surname,
            .given => &r.given,
            .collective => &r.authors,
            .deleted => &r.scratch,
        };
    }

    fn add(self: *Parser, to: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
        if (to.items.len < max_text) try to.appendSlice(self.arena, bytes[0..@min(bytes.len, max_text - to.items.len)]);
    }

    fn begin(self: *Parser, f: Field) void {
        self.field = f;
        self.field_depth = self.path.depth;
    }

    /// Which field, if any, the element just opened holds.
    fn start(self: *Parser, name: []const u8, attrs: Attrs) Allocator.Error!void {
        const p = &self.path;
        const r = &self.record;
        if (self.inside == 0) {
            if (std.mem.eql(u8, name, "PubmedArticle") or std.mem.eql(u8, name, "article")) {
                r.reset();
                self.inside = p.depth;
                self.pubmed = name[0] == 'P';
                self.dated = false;
                if (std.mem.eql(u8, attribute(attrs, "article-type"), "retracted-article")) r.retracted = true;
            } else if (std.mem.eql(u8, name, "PMID") and p.is(1, "DeleteCitation")) {
                r.scratch.clearRetainingCapacity();
                self.begin(.deleted);
            }
            return;
        }
        if (self.skip_depth != 0) return;
        if (self.field) |f| {
            // Inside running text: paragraphs and headings keep their places.
            if (f == .body or f == .abstract) {
                const to = self.list(f);
                if (std.mem.eql(u8, name, "title")) try self.add(to, "\n\n## ") else if (std.mem.eql(u8, name, "p") or std.mem.eql(u8, name, "tr") or std.mem.eql(u8, name, "list-item")) try self.add(to, "\n\n") else if (std.mem.eql(u8, name, "td") or std.mem.eql(u8, name, "th")) try self.add(to, " | ");
                if (std.mem.eql(u8, name, "tex-math") or std.mem.eql(u8, name, "object-id") or std.mem.eql(u8, name, "supplementary-material")) self.skip_depth = p.depth;
            }
            return;
        }
        if (self.pubmed) {
            if (std.mem.eql(u8, name, "PMID") and p.is(1, "MedlineCitation")) self.begin(.pmid) else if (std.mem.eql(u8, name, "ArticleTitle")) self.begin(.title) else if (std.mem.eql(u8, name, "AbstractText") and p.is(1, "Abstract")) {
                try self.add(&r.abstract, "\n\n");
                const label = attribute(attrs, "Label");
                if (label.len > 0) {
                    try self.add(&r.abstract, label);
                    try self.add(&r.abstract, ": ");
                }
                self.begin(.abstract_part);
            } else if (std.mem.eql(u8, name, "Title") and p.is(1, "Journal")) self.begin(.journal) else if (p.is(1, "PubDate") and std.mem.eql(u8, name, "Year")) self.begin(.year) else if (p.is(1, "PubDate") and std.mem.eql(u8, name, "Month")) self.begin(.month) else if (p.is(1, "PubDate") and std.mem.eql(u8, name, "Day")) self.begin(.day) else if (p.is(1, "PubDate") and std.mem.eql(u8, name, "MedlineDate")) self.begin(.year) else if (p.is(1, "Author") and std.mem.eql(u8, name, "LastName")) self.begin(.surname) else if (p.is(1, "Author") and std.mem.eql(u8, name, "ForeName")) self.begin(.given) else if (p.is(1, "Author") and std.mem.eql(u8, name, "CollectiveName")) {
                if (r.authors.items.len > 0) try self.add(&r.authors, "; ");
                self.begin(.collective);
            } else if (std.mem.eql(u8, name, "PublicationType")) {
                if (r.types.items.len > 0) try self.add(&r.types, "; ");
                self.begin(.type);
            } else if (std.mem.eql(u8, name, "DescriptorName") and p.is(1, "MeshHeading")) {
                if (r.subjects.items.len > 0) try self.add(&r.subjects, "; ");
                self.begin(.subject);
            } else if (std.mem.eql(u8, name, "Language") and p.is(1, "Article")) {
                if (r.language.items.len == 0) self.begin(.language);
            } else if (std.mem.eql(u8, name, "ArticleId") and p.is(2, "PubmedData")) {
                const t = attribute(attrs, "IdType");
                if (std.mem.eql(u8, t, "doi")) self.begin(.doi) else if (std.mem.eql(u8, t, "pmc")) self.begin(.pmcid);
            } else if (std.mem.eql(u8, name, "CommentsCorrections")) {
                const t = attribute(attrs, "RefType");
                if (std.mem.eql(u8, t, "RetractionIn")) r.retracted = true;
                if (std.mem.eql(u8, t, "ExpressionOfConcernIn")) r.concern = true;
            }
            return;
        }
        // JATS. Peer review letters and replies are articles of their own inside the article: left out.
        if (std.mem.eql(u8, name, "sub-article") or std.mem.eql(u8, name, "response") or std.mem.eql(u8, name, "ref-list")) {
            self.skip_depth = p.depth;
        } else if (std.mem.eql(u8, name, "article-id")) {
            const t = attribute(attrs, "pub-id-type");
            if (std.mem.eql(u8, t, "pmid")) self.begin(.pmid) else if (std.mem.eql(u8, t, "pmc") or std.mem.eql(u8, t, "pmcid")) {
                if (r.pmcid.items.len == 0) self.begin(.pmcid);
            } else if (std.mem.eql(u8, t, "doi")) self.begin(.doi);
        } else if (std.mem.eql(u8, name, "article-title") and p.is(1, "title-group") and p.is(2, "article-meta")) self.begin(.title) else if (std.mem.eql(u8, name, "journal-title")) self.begin(.journal) else if (std.mem.eql(u8, name, "abstract") and p.is(1, "article-meta")) self.begin(.abstract) else if (std.mem.eql(u8, name, "body") and p.is(1, "article")) self.begin(.body) else if (std.mem.eql(u8, name, "contrib")) {
            const t = attribute(attrs, "contrib-type");
            self.author = t.len == 0 or std.mem.eql(u8, t, "author");
        } else if (self.author and std.mem.eql(u8, name, "surname") and (p.is(2, "contrib") or p.is(3, "contrib"))) self.begin(.surname) else if (self.author and std.mem.eql(u8, name, "given-names") and (p.is(2, "contrib") or p.is(3, "contrib"))) self.begin(.given) else if (std.mem.eql(u8, name, "pub-date") and p.is(1, "article-meta")) {
            self.dated = r.year.items.len > 0;
        } else if (!self.dated and p.is(1, "pub-date") and p.is(2, "article-meta") and std.mem.eql(u8, name, "year")) self.begin(.year) else if (!self.dated and p.is(1, "pub-date") and p.is(2, "article-meta") and std.mem.eql(u8, name, "month")) self.begin(.month) else if (!self.dated and p.is(1, "pub-date") and p.is(2, "article-meta") and std.mem.eql(u8, name, "day")) self.begin(.day) else if (std.mem.eql(u8, name, "license")) {
            try self.add(&r.license, attribute(attrs, "xlink:href"));
        } else if (std.mem.eql(u8, name, "ali:license_ref")) {
            if (r.license.items.len == 0) self.begin(.license);
        } else if (std.mem.eql(u8, name, "related-article")) {
            if (std.mem.eql(u8, attribute(attrs, "related-article-type"), "retraction-forward")) r.retracted = true;
        }
    }

    fn text(self: *Parser, bytes: []const u8) Allocator.Error!void {
        if (self.skip_depth != 0) return;
        const f = self.field orelse return;
        // Source files are indented: a line break in running text is a space.
        const to = self.list(f);
        var rest = bytes;
        while (rest.len > 0) {
            const n = std.mem.indexOfAny(u8, rest, "\r\n\t") orelse rest.len;
            try self.add(to, rest[0..n]);
            if (n == rest.len) break;
            if (to.items.len > 0 and to.items[to.items.len - 1] != ' ' and to.items[to.items.len - 1] != '\n') try self.add(to, " ");
            rest = rest[n + 1 ..];
            rest = std.mem.trimStart(u8, rest, " \r\n\t");
        }
    }

    /// The event the closing element finishes, if it finishes one.
    fn end(self: *Parser) Allocator.Error!?Event {
        const depth = self.path.depth;
        defer self.path.depth -|= 1;
        if (self.skip_depth != 0) {
            if (depth == self.skip_depth) self.skip_depth = 0;
            return null;
        }
        if (self.field) |f| {
            if (depth != self.field_depth) return null;
            self.field = null;
            if (f == .deleted) return .{ .deleted = std.mem.trim(u8, self.record.scratch.items, " ") };
        }
        const r = &self.record;
        // An author's two names are complete when the element holding them closes.
        if (r.surname.items.len > 0 and (self.path.is(0, "Author") or self.path.is(0, "name") or self.path.is(0, "contrib"))) {
            if (r.authors.items.len > 0) try self.add(&r.authors, "; ");
            try self.add(&r.authors, r.surname.items);
            if (r.given.items.len > 0) {
                try self.add(&r.authors, ", ");
                try self.add(&r.authors, r.given.items);
            }
            r.surname.clearRetainingCapacity();
            r.given.clearRetainingCapacity();
        }
        if (depth == self.inside) {
            self.inside = 0;
            return .{ .article = r };
        }
        return null;
    }

    /// The next record of `rd`, or null at its end.
    pub fn next(self: *Parser, rd: *xml.Reader) xml.Error!?Event {
        while (true) {
            switch (try rd.next()) {
                .start_element => |s| {
                    self.path.push(s.name.qualified);
                    try self.start(s.name.qualified, s.attributes);
                },
                .end_element => if (try self.end()) |event| return event,
                .text => |t| try self.text(t),
                .cdata => |t| try self.text(t),
                .end_of_document => return null,
                else => {},
            }
        }
    }
};

fn monthNumber(text: []const u8) u8 {
    if (std.fmt.parseInt(u8, text, 10)) |n| return n else |_| {}
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (names, 1..) |n, i| if (std.ascii.startsWithIgnoreCase(text, n)) return @intCast(i);
    return 1;
}

/// The languages PubMed names with three letters that are common enough to filter by.
fn languageCode(three: []const u8) ?[]const u8 {
    const codes = [_][2][]const u8{ .{ "eng", "en" }, .{ "ger", "de" }, .{ "fre", "fr" }, .{ "spa", "es" }, .{ "ita", "it" }, .{ "lat", "la" }, .{ "rus", "ru" }, .{ "jpn", "ja" }, .{ "chi", "zh" }, .{ "por", "pt" }, .{ "dut", "nl" }, .{ "pol", "pl" } };
    for (codes) |c| if (std.mem.eql(u8, three, c[0])) return c[1];
    return null;
}

fn trimmed(list: std.ArrayList(u8)) []const u8 {
    return std.mem.trim(u8, list.items, " \n");
}

/// The document of a record; null if it has no identifier or nothing to say.
pub fn documentOf(arena: Allocator, source: []const u8, pubmed: bool, r: *const Record) Allocator.Error!?doc.Document {
    const pmid = trimmed(r.pmid);
    const doi = trimmed(r.doi);
    var pmcid = trimmed(r.pmcid);
    if (pmcid.len > 0 and std.ascii.isDigit(pmcid[0])) pmcid = try std.fmt.allocPrint(arena, "PMC{s}", .{pmcid});
    const id = if (pubmed) pmid else if (pmcid.len > 0) pmcid else if (doi.len > 0) doi else pmid;
    const title = trimmed(r.title);
    if (id.len == 0 or (title.len == 0 and r.abstract.items.len == 0 and r.body.items.len == 0)) return null;
    const retracted = r.retracted or std.mem.indexOf(u8, r.types.items, "Retracted Publication") != null;

    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "# {s}\n\n", .{title});
    if (retracted) try text.appendSlice(arena, "**This article has been retracted.**\n\n");
    if (r.concern) try text.appendSlice(arena, "**An expression of concern has been published about this article.**\n\n");
    const year_text = trimmed(r.year);
    const year = year_text[0..@min(4, year_text.len)];
    if (r.authors.items.len > 0) try text.print(arena, "{s}\n\n", .{r.authors.items});
    try text.print(arena, "{s}{s}{s}\n", .{ trimmed(r.journal), if (year.len > 0) ", " else "", year });
    if (doi.len > 0) try text.print(arena, "DOI: {s}\n", .{doi});
    if (pmid.len > 0) try text.print(arena, "PMID: {s}\n", .{pmid});
    if (pmcid.len > 0) try text.print(arena, "PMCID: {s}\n", .{pmcid});
    if (r.types.items.len > 0) try text.print(arena, "Type: {s}\n", .{r.types.items});
    if (r.subjects.items.len > 0) try text.print(arena, "Subjects: {s}\n", .{r.subjects.items});
    if (r.license.items.len > 0) try text.print(arena, "Licence: {s}\n", .{trimmed(r.license)});
    if (r.abstract.items.len > 0) try text.print(arena, "\n## Abstract\n\n{s}\n", .{trimmed(r.abstract)});
    if (r.body.items.len > 0) try text.print(arena, "\n{s}\n", .{trimmed(r.body)});

    var extras: std.ArrayList(doc.Extra) = .empty;
    try extras.append(arena, .{ .key = "tag", .value = "journal-article" });
    if (retracted) try extras.append(arena, .{ .key = "tag", .value = "retracted" });
    if (doi.len > 0) try extras.append(arena, .{ .key = "doi", .value = try arena.dupe(u8, doi) });

    var date: ?i64 = null;
    if (year.len == 4) date = caselaw.dateOf(try std.fmt.allocPrint(arena, "{s}-{d}-{d}", .{ year, monthNumber(trimmed(r.month)), std.fmt.parseInt(u8, trimmed(r.day), 10) catch 1 }));
    const url = if (pubmed) try std.fmt.allocPrint(arena, "https://pubmed.ncbi.nlm.nih.gov/{s}/", .{pmid}) else if (pmcid.len > 0) try std.fmt.allocPrint(arena, "https://europepmc.org/article/PMC/{s}", .{pmcid}) else if (doi.len > 0) try std.fmt.allocPrint(arena, "https://doi.org/{s}", .{doi}) else try std.fmt.allocPrint(arena, "https://pubmed.ncbi.nlm.nih.gov/{s}/", .{pmid});
    return .{
        .connector = source,
        .source_id = try arena.dupe(u8, id),
        .source_dataset = if (pubmed) "PubMed" else "Open access journals",
        .canonical_url = url,
        .title = try std.fmt.allocPrint(arena, "{s}{s}", .{ if (retracted) "[Retracted] " else "", if (title.len > 0) title else id }),
        .text = text.items,
        .language = if (pubmed) languageCode(trimmed(r.language)) else "en",
        .content_type = "text/markdown",
        .published_at = date,
        .extra = extras.items,
    };
}

pub const JournalsConnector = struct {
    gpa: Allocator,
    io: Io,
    name: []const u8,
    path: []const u8,
    checkpoint_buf: [512]u8 = undefined,

    pub fn init(gpa: Allocator, io: Io, source: config.Source) Allocator.Error!JournalsConnector {
        const name = try gpa.dupe(u8, source.name);
        errdefer gpa.free(name);
        return .{ .gpa = gpa, .io = io, .name = name, .path = try gpa.dupe(u8, source.optionString("path").?) };
    }

    pub fn deinit(self: *JournalsConnector) void {
        self.gpa.free(self.name);
        self.gpa.free(self.path);
        self.* = undefined;
    }

    pub fn connector(self: *JournalsConnector) api.Connector {
        return .{ .ptr = self, .vtable = &.{ .info = info, .run = run } };
    }

    fn info(_: *anyopaque) api.Info {
        return .{ .kind = kind, .requires_network = false, .resumable = true };
    }

    fn before(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    /// What one run is doing with one file.
    const Work = struct {
        self: *JournalsConnector,
        sink: api.Sink,
        control: *api.Control,
        file: []const u8,
        /// Records of this file already done by an earlier run, and seen by this one.
        done: u64,
        seen: u64 = 0,
        arena: std.heap.ArenaAllocator,
        parser_arena: std.heap.ArenaAllocator,

        /// Reads one XML stream; false when the run must stop.
        fn stream(w: *Work, parser: *Parser, source: *Io.Reader) (Allocator.Error || error{Unreadable})!bool {
            var rd = xml.Reader.init(w.self.gpa, source, .{ .namespaces = false, .max_token_bytes = 8 * 1024 * 1024 }, null);
            defer rd.deinit();
            while (true) {
                if (w.control.isCancelled()) return false;
                const event = (parser.next(&rd) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreadable) orelse return true;
                w.seen += 1;
                if (w.seen <= w.done) continue;
                _ = w.arena.reset(.retain_capacity);
                const a = w.arena.allocator();
                switch (event) {
                    .deleted => |id| w.sink.remove(w.self.name, id) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Stopped => return false,
                        error.Rejected => {},
                    },
                    .article => |record| if (try documentOf(a, w.self.name, parser.pubmed, record)) |d| {
                        if (w.sink.submit(d)) |_| {
                            _ = w.control.submitted.fetchAdd(1, .monotonic);
                        } else |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Stopped => return false,
                            error.Rejected => {},
                        }
                    } else w.control.rejectAt(.unreadable, w.file),
                }
                if (w.seen % checkpoint_every == 0) {
                    const at = std.fmt.bufPrint(&w.self.checkpoint_buf, "{s}#{d}", .{ w.file, w.seen }) catch continue;
                    w.sink.checkpoint(at) catch return false;
                }
            }
        }
    };

    fn run(ptr: *anyopaque, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8) api.RunError!api.Outcome {
        const self: *JournalsConnector = @ptrCast(@alignCast(ptr));
        var run_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer run_arena.deinit();
        const a = run_arena.allocator();
        var root = Io.Dir.cwd().openDir(self.io, self.path, .{ .iterate = true }) catch return error.InvalidSource;
        defer root.close(self.io);
        var files: std.ArrayList([]const u8) = .empty;
        var it = root.iterate();
        while (it.next(self.io) catch return error.InvalidSource) |e| {
            if (e.kind == .file and (std.mem.endsWith(u8, e.name, ".xml.gz") or std.mem.endsWith(u8, e.name, ".zip"))) try files.append(a, try a.dupe(u8, e.name));
        }
        std.mem.sort([]const u8, files.items, {}, before);

        // Where an earlier run stopped: "file" when it finished the file, "file#n" after n records of it.
        var last: []const u8 = "";
        var last_done: u64 = 0;
        if (resume_from) |r| {
            const hash = std.mem.lastIndexOfScalar(u8, r, '#');
            last = try a.dupe(u8, r[0 .. hash orelse r.len]);
            if (hash) |h| last_done = std.fmt.parseInt(u64, r[h + 1 ..], 10) catch 0;
        }
        var work: Work = .{ .self = self, .sink = sink, .control = control, .file = "", .done = 0, .arena = .init(self.gpa), .parser_arena = .init(self.gpa) };
        defer work.arena.deinit();
        defer work.parser_arena.deinit();
        for (files.items, 0..) |name, i| {
            control.setProgress(i, files.items.len);
            const order = std.mem.order(u8, name, last);
            if (order == .lt or (order == .eq and last_done == 0)) continue;
            work.file = name;
            work.done = if (order == .eq) last_done else 0;
            work.seen = 0;
            _ = work.parser_arena.reset(.retain_capacity);
            var parser: Parser = .{ .arena = work.parser_arena.allocator() };
            const finished = readFile(self, root, &work, &parser) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => blk: {
                    control.rejectAt(.unreadable, name);
                    break :blk true;
                },
            };
            if (!finished) return .{ .interrupted = true };
            sink.checkpoint(name) catch return .{ .interrupted = true };
        }
        control.setProgress(files.items.len, files.items.len);
        return .{};
    }

    fn readFile(self: *JournalsConnector, root: Io.Dir, work: *Work, parser: *Parser) (Allocator.Error || error{Unreadable})!bool {
        const file = root.openFile(self.io, work.file, .{}) catch return error.Unreadable;
        defer file.close(self.io);
        if (std.mem.endsWith(u8, work.file, ".xml.gz")) {
            var buf: [64 * 1024]u8 = undefined;
            var reader = file.reader(self.io, &buf);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var gz: std.compress.flate.Decompress = .init(&reader.interface, .gzip, &window);
            return work.stream(parser, &gz.reader);
        }
        var list_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer list_arena.deinit();
        var zip: ziparchive.Archive = undefined;
        zip.openUpTo(list_arena.allocator(), self.io, file, max_zip_entries) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
        var entry_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer entry_arena.deinit();
        for (zip.entries, 0..) |entry, n| {
            if (!std.mem.endsWith(u8, entry.name, ".xml")) continue;
            // One record an entry: what an earlier run did need not be unpacked again.
            if (work.seen < work.done) {
                work.seen += 1;
                continue;
            }
            _ = entry_arena.reset(.retain_capacity);
            const bytes = zip.readEntry(entry_arena.allocator(), entry, max_article_bytes) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                work.control.rejectAt(.unreadable, entry.name);
                continue;
            };
            var source: Io.Reader = .fixed(bytes);
            parser.path = .{};
            parser.inside = 0;
            parser.field = null;
            parser.skip_depth = 0;
            const going = work.stream(parser, &source) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => blk: {
                    work.control.rejectAt(.unreadable, zip.entries[n].name);
                    break :blk true;
                },
            };
            if (!going) return false;
        }
        return true;
    }
};

const testing = std.testing;

fn parseAll(a: Allocator, source: []const u8, out: *std.ArrayList(doc.Document), deleted: *std.ArrayList([]const u8)) !void {
    var src: Io.Reader = .fixed(source);
    var rd = xml.Reader.init(testing.allocator, &src, .{ .namespaces = false }, null);
    defer rd.deinit();
    var parser: Parser = .{ .arena = a };
    while (try parser.next(&rd)) |event| switch (event) {
        .deleted => |id| try deleted.append(a, try a.dupe(u8, id)),
        .article => |r| if (try documentOf(a, "j", parser.pubmed, r)) |d| try out.append(a, d),
    };
}

test "a PubMed citation keeps its own identifiers, says it was retracted, and deletions are listed" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var docs: std.ArrayList(doc.Document) = .empty;
    var deleted: std.ArrayList([]const u8) = .empty;
    try parseAll(a,
        \\<?xml version="1.0"?><!DOCTYPE PubmedArticleSet PUBLIC "x" "y.dtd"><PubmedArticleSet><PubmedArticle>
        \\<MedlineCitation><PMID Version="1">7</PMID><Article><Journal><JournalIssue><PubDate><Year>2001</Year><Month>Mar</Month></PubDate></JournalIssue><Title>Journal of Examples</Title></Journal>
        \\<ArticleTitle>On <i>invented</i> things</ArticleTitle><Abstract><AbstractText Label="AIM">To test.</AbstractText></Abstract>
        \\<AuthorList><Author><LastName>Roe</LastName><ForeName>Jan</ForeName></Author><Author><CollectiveName>A Group</CollectiveName></Author></AuthorList><Language>eng</Language></Article>
        \\<CommentsCorrectionsList><CommentsCorrections RefType="RetractionIn"><PMID Version="1">99</PMID></CommentsCorrections></CommentsCorrectionsList></MedlineCitation>
        \\<PubmedData><ArticleIdList><ArticleId IdType="doi">10.1/own</ArticleId></ArticleIdList>
        \\<ReferenceList><Reference><ArticleIdList><ArticleId IdType="doi">10.1/cited</ArticleId></ArticleIdList></Reference></ReferenceList></PubmedData>
        \\</PubmedArticle><DeleteCitation><PMID Version="1">3</PMID><PMID Version="1">4</PMID></DeleteCitation></PubmedArticleSet>
    , &docs, &deleted);
    try testing.expectEqual(@as(usize, 1), docs.items.len);
    const d = docs.items[0];
    try testing.expectEqualStrings("7", d.source_id);
    try testing.expectEqualStrings("[Retracted] On invented things", d.title.?);
    try testing.expectEqualStrings("en", d.language.?);
    try testing.expect(std.mem.indexOf(u8, d.text.?, "Roe, Jan; A Group") != null);
    try testing.expect(std.mem.indexOf(u8, d.text.?, "AIM: To test.") != null);
    try testing.expect(std.mem.indexOf(u8, d.text.?, "DOI: 10.1/own") != null and std.mem.indexOf(u8, d.text.?, "10.1/cited") == null);
    try testing.expectEqual(@as(usize, 2), deleted.items.len);
    try testing.expectEqualStrings("4", deleted.items[1]);
}

test "a JATS article keeps its sections, and leaves out the reference list and review letters" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var docs: std.ArrayList(doc.Document) = .empty;
    var deleted: std.ArrayList([]const u8) = .empty;
    try parseAll(a,
        \\<articles><article article-type="research-article"><front><journal-meta><journal-title-group><journal-title>Open Examples</journal-title></journal-title-group></journal-meta>
        \\<article-meta><article-id pub-id-type="pmcid">123</article-id><article-id pub-id-type="doi">10.2/x</article-id><title-group><article-title>A study</article-title></title-group>
        \\<contrib-group><contrib contrib-type="author"><name><surname>Doe</surname><given-names>Sam</given-names></name></contrib><contrib contrib-type="editor"><name><surname>Editor</surname></name></contrib></contrib-group>
        \\<pub-date><day>2</day><month>5</month><year>2020</year></pub-date><permissions><license xlink:href="https://creativecommons.org/licenses/by/4.0/"/></permissions>
        \\<abstract><p>Short.</p></abstract></article-meta></front>
        \\<body><sec><title>Methods</title><p>We looked at
        \\   things.</p></sec></body><back><ref-list><ref><article-title>Cited work</article-title></ref></ref-list></back>
        \\<sub-article><body><p>Reviewer says no.</p></body></sub-article></article></articles>
    , &docs, &deleted);
    try testing.expectEqual(@as(usize, 1), docs.items.len);
    const t = docs.items[0].text.?;
    try testing.expectEqualStrings("PMC123", docs.items[0].source_id);
    try testing.expect(std.mem.indexOf(u8, t, "Doe, Sam\n") != null and std.mem.indexOf(u8, t, "Editor") == null);
    try testing.expect(std.mem.indexOf(u8, t, "## Methods\n\nWe looked at things.") != null);
    try testing.expect(std.mem.indexOf(u8, t, "Cited work") == null and std.mem.indexOf(u8, t, "Reviewer") == null);
    try testing.expect(std.mem.indexOf(u8, t, "Licence: https://creativecommons.org") != null);
}
