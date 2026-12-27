//! The statutes connector: indexes codes of law from a local folder, one document for each section, so that an answer
//! can cite the section. It reads two published forms and never uses the network:
//!
//!   * the U.S. Code in USLM XML, as uscode.house.gov offers it (`xml_uscAll@RELEASE.zip`, one `uscNN.xml` a title);
//!   * the Code of Federal Regulations as GovInfo offers the eCFR (`title-N/ECFR-titleN.xml`), one section each;
//!   * the Public Laws and the Statutes at Large as GovInfo offers them (`PLAW-*.zip`, `STATUTE-N.xml`), one law each;
//!   * the Michigan Compiled Laws as legislature.mi.gov offers them (`Chapter N.xml`, UTF-16);
//!   * the Michigan Court Rules as courts.michigan.gov offers them (one PDF, read with `pdftotext`; see courtrules.zig).
//!
//! When the folder holds several releases of the whole U.S. Code only the newest is read. The editors' notes of a U.S.
//! Code section (amendments, references) are kept under a heading that says they are not the law
//! (docs/decisions/0086).
//!
//! Options:
//!   path   required: the folder holding the zips or XML files (subfolders are not read)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const xml = @import("xmlzig");
const config = @import("../config.zig");
const api = @import("../connector.zig");
const doc = @import("../document.zig");
const ziparchive = @import("../ziparchive.zig");
const courtrules = @import("courtrules.zig");

pub const kind = "statutes";
const max_file_bytes = 512 * 1024 * 1024;
const max_zip_entries = 10000;
/// The text of one section, notes and all; what is beyond it is left out.
const max_section_bytes = 2 * 1024 * 1024;

fn key(buf: []u8, source: config.Source, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "source[{s}].{s}", .{ source.name, name }) catch name;
}

pub fn validate(source: config.Source, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    for (source.options) |o| if (!std.mem.eql(u8, o.key, "path")) {
        diag.set("", key(&kbuf, source, o.key), "unknown option for kind \"statutes\"", .{});
        return error.UnknownKey;
    };
    const path = source.option("path") orelse {
        diag.set("", key(&kbuf, source, "path"), "is required for kind \"statutes\"", .{});
        return error.InvalidValue;
    };
    if (path != .string or path.string.len == 0) {
        diag.set("", key(&kbuf, source, "path"), "expected a folder", .{});
        return error.InvalidValue;
    }
}

// ------------------------------------------------------------------ sections

/// One section of a code.
pub const Section = struct {
    /// Stable within the source: `usc/18/4`, `mcl/750.1`.
    id: []const u8,
    /// `18 U.S.C. § 4`, `MCL 750.1`.
    citation: []const u8,
    heading: []const u8,
    /// Which code: becomes a tag.
    code: []const u8,
    body: []const u8,
    /// Where it was enacted and amended.
    history: []const u8 = "",
    /// Notes by the publisher, which are not the law.
    notes: []const u8 = "",
    /// The act or chapter it belongs to.
    within: []const u8 = "",
    repealed: bool = false,
    url: []const u8,
};

/// The Markdown of a section.
pub fn markdown(arena: Allocator, s: Section) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "# {s}. {s}{s}\n\n", .{ s.citation, s.heading, if (s.repealed) " (repealed)" else "" });
    if (s.within.len > 0) try out.print(arena, "{s}\n\n", .{s.within});
    if (s.body.len > 0) try out.print(arena, "{s}\n\n", .{s.body});
    if (s.history.len > 0) try out.print(arena, "History: {s}\n\n", .{s.history});
    if (s.notes.len > 0) try out.print(arena, "## Notes (the editors' words, not the law)\n\n{s}\n", .{s.notes});
    return out.items;
}

/// Text gathered from markup: runs of white space become one space, `brk` ends a paragraph.
const Gather = struct {
    out: std.ArrayList(u8) = .empty,
    space: bool = false,
    broken: bool = false,

    fn add(self: *Gather, arena: Allocator, text: []const u8) Allocator.Error!void {
        for (text) |c| {
            if (std.ascii.isWhitespace(c)) {
                self.space = true;
                continue;
            }
            if (self.out.items.len >= max_section_bytes) return;
            if (self.out.items.len > 0) {
                if (self.broken) try self.out.appendSlice(arena, "\n\n") else if (self.space) try self.out.append(arena, ' ');
            }
            // A line that would read as a Markdown heading.
            if (c == '#' and (self.broken or self.out.items.len == 0)) try self.out.append(arena, '\\');
            self.broken = false;
            self.space = false;
            try self.out.append(arena, c);
        }
    }

    fn brk(self: *Gather) void {
        self.broken = true;
    }

    fn gap(self: *Gather) void {
        self.space = true;
    }
};

fn attribute(list: []const xml.Attribute, name: []const u8) ?[]const u8 {
    for (list) |a| if (std.mem.eql(u8, a.name.qualified, name)) return a.value;
    return null;
}

fn oneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Called for each section as it is read; an error stops the reading.
pub const Sink = struct {
    ctx: *anyopaque,
    section: *const fn (ctx: *anyopaque, s: Section) anyerror!void,
};

pub const ReadError = error{ BadFile, OutOfMemory, Stopped };

const Uslm = struct {
    /// Depth of the `<section>` being read; 0: none.
    section: usize = 0,
    ident: []const u8 = "",
    repealed: bool = false,
    num: Gather = .{},
    heading: Gather = .{},
    body: Gather = .{},
    credit: Gather = .{},
    notes: Gather = .{},
    /// Depth of the direct child being read, and where its text goes.
    child: usize = 0,
    into: enum { body, num, heading, credit, notes } = .body,
    /// Depth of a note or a quotation outside a section, whose sections are not sections of the code.
    outside: usize = 0,
};

const uslm_starts_paragraph = [_][]const u8{ "subsection", "paragraph", "subparagraph", "clause", "subclause", "item", "subitem", "note", "tr", "level" };
const uslm_ends_paragraph = [_][]const u8{ "p", "content", "chapeau", "continuation", "heading", "note", "tr", "table" };

/// `/us/usc/t18/s4` as title `18` and section `4`.
fn uscParts(ident: []const u8) ?[2][]const u8 {
    const prefix = "/us/usc/t";
    if (!std.mem.startsWith(u8, ident, prefix)) return null;
    const rest = ident[prefix.len..];
    const slash = std.mem.indexOf(u8, rest, "/s") orelse return null;
    const title = rest[0..slash];
    const section = rest[slash + 2 ..];
    if (title.len == 0 or section.len == 0 or std.mem.indexOfScalar(u8, section, '/') != null) return null;
    return .{ title, section };
}

/// Reads an XML file of one of the two forms, giving each section to `sink`. `scratch` is emptied after each section.
pub fn read(gpa: Allocator, scratch: *std.heap.ArenaAllocator, bytes: []const u8, sink: Sink) ReadError!void {
    var parser_arena = std.heap.ArenaAllocator.init(gpa);
    defer parser_arena.deinit();
    var src: Io.Reader = .fixed(bytes);
    var rd = xml.Reader.init(parser_arena.allocator(), &src, .{ .doctype = .reject, .max_token_bytes = 4 * 1024 * 1024 }, null);
    defer rd.deinit();
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
        switch (ev) {
            .start_element => |s| {
                if (std.mem.eql(u8, s.name.qualified, "uscDoc")) return readUslm(scratch, &rd, sink);
                if (std.mem.eql(u8, s.name.qualified, "MCLChapterInfo")) return readMcl(gpa, scratch, &rd, sink);
                if (std.mem.eql(u8, s.name.qualified, "statutesAtLarge")) return readLaws(scratch, &rd, sink, 1);
                if (std.mem.eql(u8, s.name.qualified, "pLaw")) return readLaws(scratch, &rd, sink, 0);
                if (std.mem.eql(u8, s.name.qualified, "DLPSTEXTCLASS")) return readEcfr(gpa, scratch, &rd, sink);
                return error.BadFile;
            },
            .end_of_document => return error.BadFile,
            else => {},
        }
    }
}

fn readUslm(scratch: *std.heap.ArenaAllocator, rd: *xml.Reader, sink: Sink) ReadError!void {
    var depth: usize = 1;
    var u: Uslm = .{};
    // Title 28 prints supplemental rules after the Civil Rules, under the same identifiers as Rules 1 to 8.
    var civil: [128]bool = @splat(false);
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
        const a = scratch.allocator();
        switch (ev) {
            .start_element => |s| {
                depth += 1;
                const name = s.name.qualified;
                if (u.section == 0) {
                    if (u.outside == 0 and oneOf(name, &.{ "note", "notes", "quotedContent", "toc" })) u.outside = depth;
                    // The appendices of Titles 11, 18 and 28 hold the federal rules, one `<courtRule>` each.
                    const rule = std.mem.eql(u8, name, "courtRule");
                    if (u.outside == 0 and (rule or std.mem.eql(u8, name, "section"))) {
                        const ident = attribute(s.attributes, "identifier") orelse "";
                        if (if (rule) ruleParts(ident) == null else uscParts(ident) == null) continue;
                        _ = scratch.reset(.retain_capacity);
                        u = .{ .section = depth };
                        u.ident = try scratch.allocator().dupe(u8, ident);
                        const status = attribute(s.attributes, "status") orelse "";
                        u.repealed = std.mem.eql(u8, status, "repealed");
                    }
                    continue;
                }
                if (depth == u.section + 1) {
                    u.child = depth;
                    u.into = if (std.mem.eql(u8, name, "num")) .num else if (std.mem.eql(u8, name, "heading")) .heading else if (std.mem.eql(u8, name, "sourceCredit")) .credit else if (oneOf(name, &.{ "notes", "note" })) .notes else .body;
                }
                if (oneOf(name, &uslm_starts_paragraph)) switch (u.into) {
                    .body => u.body.brk(),
                    .notes => u.notes.brk(),
                    else => {},
                };
                if (oneOf(name, &.{ "num", "td", "th" })) {
                    u.body.gap();
                    u.notes.gap();
                }
            },
            .end_element => |e| {
                const name = e.name.qualified;
                if (u.section != 0) {
                    if (oneOf(name, &uslm_ends_paragraph)) switch (u.into) {
                        .body => u.body.brk(),
                        .notes => u.notes.brk(),
                        else => {},
                    };
                    if (std.mem.eql(u8, name, "num")) {
                        u.body.gap();
                        u.notes.gap();
                    }
                    if (depth == u.section) {
                        var supplemental = false;
                        if (ruleParts(u.ident)) |rule| if (std.mem.eql(u8, rule[0], "Fed. R. Civ. P.")) {
                            const n = std.fmt.parseInt(u8, rule[1], 10) catch 0;
                            if (n > 0 and n < 128) {
                                supplemental = civil[n];
                                civil[n] = true;
                            }
                        };
                        try emitUsc(a, u, supplemental, sink);
                        u = .{};
                    } else if (depth == u.child) {
                        u.child = 0;
                        u.into = .body;
                    }
                } else if (depth == u.outside) u.outside = 0;
                depth -= 1;
                if (depth == 0) return;
            },
            .text => |t| if (u.section != 0) switch (u.into) {
                .body => try u.body.add(a, t),
                .num => try u.num.add(a, t),
                .heading => try u.heading.add(a, t),
                .credit => try u.credit.add(a, t),
                .notes => try u.notes.add(a, t),
            },
            .end_of_document => return,
            else => {},
        }
    }
}

const Law = struct {
    /// Depth of the `<pLaw>`; meaningful while `in`.
    at: usize = 0,
    in: bool = false,
    title: Gather = .{},
    /// `Public Law 99–241` and `100 Stat. 3`, a line each.
    cited: Gather = .{},
    date: Gather = .{},
    body: Gather = .{},
    notes: Gather = .{},
    /// The pages of the Statutes at Large after the first, as `100p4`.
    pages: Gather = .{},
    child: usize = 0,
    into: enum { body, title, cited, date, notes, skip } = .body,
};

/// USLM session laws: every `<pLaw>`, whether it is the file's root (`outer` 0) or one of a volume's (1).
fn readLaws(scratch: *std.heap.ArenaAllocator, rd: *xml.Reader, sink: Sink, outer: usize) ReadError!void {
    var depth: usize = 1;
    var u: Law = .{ .in = outer == 0, .at = 1 };
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
        const a = scratch.allocator();
        switch (ev) {
            .start_element => |s| {
                depth += 1;
                const name = s.name.qualified;
                if (!u.in) {
                    if (std.mem.eql(u8, name, "pLaw")) {
                        _ = scratch.reset(.retain_capacity);
                        u = .{ .in = true, .at = depth };
                    }
                    continue;
                }
                if (std.mem.eql(u8, name, "page")) {
                    const ident = attribute(s.attributes, "identifier") orelse "";
                    if (std.mem.startsWith(u8, ident, "/us/stat/")) {
                        var parts = std.mem.splitScalar(u8, ident["/us/stat/".len..], '/');
                        const volume = parts.next() orelse "";
                        const number = parts.next() orelse "";
                        if (volume.len > 0 and number.len > 0) {
                            u.pages.gap();
                            try u.pages.add(a, try std.fmt.allocPrint(a, "{s}p{s}", .{ volume, number }));
                        }
                    }
                }
                if (u.child == 0) {
                    // What is about the law (its `meta` and running heads), its margin notes and its text.
                    u.into = if (std.mem.eql(u8, name, "dc:title")) .title else if (std.mem.eql(u8, name, "citableAs")) .cited else if (std.mem.eql(u8, name, "approvedDate") and u.date.out.items.len == 0 and depth == u.at + 2) .date else if (std.mem.eql(u8, name, "sidenote")) .notes else if (oneOf(name, &.{ "preface", "page", "dc:type", "dc:date", "dc:publisher", "dc:creator", "dc:format", "dc:language", "dc:rights", "docNumber", "processedBy", "processedDate", "congress", "session", "publicPrivate" })) .skip else .body;
                    if (u.into != .body) u.child = depth;
                    if (u.into == .cited) u.cited.brk();
                }
                if (oneOf(name, &.{ "num", "td", "th" })) u.body.gap();
            },
            .end_element => |e| {
                const name = e.name.qualified;
                if (u.in) {
                    if (u.into == .body and (oneOf(name, &uslm_ends_paragraph) or oneOf(name, &.{ "section", "longTitle", "enactingFormula" }))) u.body.brk();
                    if (std.mem.eql(u8, name, "num")) u.body.gap();
                    if (depth == u.at) {
                        try emitLaw(a, u, sink);
                        u = .{};
                    } else if (depth == u.child) {
                        u.child = 0;
                        u.into = .body;
                    }
                }
                depth -= 1;
                if (depth == 0) return;
            },
            .text => |t| if (u.in) switch (u.into) {
                .body => try u.body.add(a, t),
                .title => try u.title.add(a, t),
                .cited => try u.cited.add(a, t),
                .date => try u.date.add(a, t),
                .notes => try u.notes.add(a, t),
                .skip => {},
            },
            .end_of_document => return,
            else => {},
        }
    }
}

fn emitLaw(a: Allocator, u: Law, sink: Sink) ReadError!void {
    var law: []const u8 = "";
    var page: []const u8 = "";
    var lines = std.mem.tokenizeScalar(u8, u.cited.out.items, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " ");
        if (std.mem.indexOf(u8, line, " Stat. ") != null) page = line;
        for ([_][]const u8{ "Public Law ", "Private Law " }) |word| if (std.mem.startsWith(u8, line, word)) {
            const number = try std.mem.replaceOwned(u8, a, line[word.len..], "\u{2013}", "-");
            law = try std.fmt.allocPrint(a, "{s} {s}", .{ if (word[1] == 'u') "Pub. L." else "Pvt. L.", number });
        };
    }
    // `Public Law 99–241: To delay the referendum ...`
    var about: []const u8 = std.mem.trim(u8, u.title.out.items, " \n");
    if (std.mem.indexOf(u8, about, ": ")) |colon| if (colon < 40) {
        about = about[colon + 2 ..];
    };
    if (about.len > 160) {
        var end: usize = 160;
        while (end > 0 and about[end] != ' ') end -= 1;
        about = try std.fmt.allocPrint(a, "{s} ...", .{about[0..end]});
    }
    if (law.len == 0 and page.len == 0) return;
    const citation = if (law.len == 0) page else if (page.len == 0) law else try std.fmt.allocPrint(a, "{s} ({s})", .{ law, page });
    // A number is no identifier: GovInfo's volumes 66 and 69, among others, give different acts the same one. The page
    // together with the title and the text tell them apart: several acts start on one page, some under one title.
    var hash = std.hash.Wyhash.init(0);
    hash.update(u.title.out.items);
    hash.update(u.body.out.items);
    const id = try std.fmt.allocPrint(a, "law/{s}/{x}", .{ if (page.len > 0) page else law, hash.final() });
    const date = std.mem.trim(u8, u.date.out.items, " \n");
    sink.section(sink.ctx, .{
        .id = id,
        .citation = citation,
        .heading = std.mem.trim(u8, about, " ."),
        .code = "statutes-at-large",
        .body = u.body.out.items,
        .notes = u.notes.out.items,
        .history = if (u.pages.out.items.len == 0) "" else try std.fmt.allocPrint(a, "Pages of the Statutes at Large (volume p page): {s}", .{u.pages.out.items}),
        .within = if (date.len == 0) "" else try std.fmt.allocPrint(a, "Approved {s}", .{date}),
        .url = "https://www.govinfo.gov/app/collection/plaw",
    }) catch |e| return sinkError(e);
}

/// The XML and zip files GovInfo keeps in folders under `dir` (`title-7/ECFR-title7.xml`, `100/STATUTE-100.xml`,
/// `119/public/PLAW-119-public.zip`), as paths from the source's folder. Zips of pictures are left out.
fn govinfoFiles(arena: Allocator, io: Io, dir: Io.Dir, prefix: []const u8, depth: u32, found: *std.ArrayList([]const u8)) !void {
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const path = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, e.name });
        if (e.kind == .directory and depth < 2) {
            var inner = dir.openDir(io, e.name, .{ .iterate = true }) catch continue;
            defer inner.close(io);
            try govinfoFiles(arena, io, inner, try std.fmt.allocPrint(arena, "{s}/", .{path}), depth + 1, found);
        } else if (e.kind == .file and depth > 0 and isGovinfoFile(e.name)) try found.append(arena, path);
    }
}

fn isGovinfoFile(name: []const u8) bool {
    if (std.mem.indexOf(u8, name, "graphics") != null) return false;
    if (!std.mem.endsWith(u8, name, ".xml") and !std.mem.endsWith(u8, name, ".zip")) return false;
    return std.mem.startsWith(u8, name, "ECFR-") or std.mem.startsWith(u8, name, "STATUTE-") or std.mem.startsWith(u8, name, "PLAW-");
}

const Ecfr = struct {
    /// Depth of the section's `<DIV8>`; 0: none.
    section: usize = 0,
    title: []const u8 = "",
    number: []const u8 = "",
    heading: Gather = .{},
    body: Gather = .{},
    credit: Gather = .{},
    /// Depth of the heading or the citation being read, and where its text goes.
    child: usize = 0,
    into: enum { body, heading, credit } = .body,
};

/// The eCFR: each `<DIV8 TYPE="SECTION" N="§ 1.1" NODE="11:...">` is a section of the title its node begins with.
fn readEcfr(gpa: Allocator, scratch: *std.heap.ArenaAllocator, rd: *xml.Reader, sink: Sink) ReadError!void {
    var part_arena = std.heap.ArenaAllocator.init(gpa);
    defer part_arena.deinit();
    var part: Gather = .{};
    var in_part_head = false;
    var depth: usize = 1;
    var u: Ecfr = .{};
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
        const a = scratch.allocator();
        switch (ev) {
            .start_element => |s| {
                depth += 1;
                const name = s.name.qualified;
                const what = attribute(s.attributes, "TYPE") orelse "";
                if (u.section == 0) {
                    if (std.mem.eql(u8, name, "DIV5")) {
                        _ = part_arena.reset(.retain_capacity);
                        part = .{};
                        in_part_head = true;
                    }
                    if (!std.mem.eql(u8, name, "DIV8") or !std.mem.eql(u8, what, "SECTION")) continue;
                    const node = attribute(s.attributes, "NODE") orelse "";
                    const colon = std.mem.indexOfScalar(u8, node, ':') orelse continue;
                    const number = std.mem.trim(u8, attribute(s.attributes, "N") orelse "", " \u{a7}");
                    // `§§ 5.1-5.9` is a run of reserved numbers, not a section.
                    if (number.len == 0 or !std.ascii.isDigit(number[0]) or std.mem.indexOfAny(u8, number, " ,") != null) continue;
                    _ = scratch.reset(.retain_capacity);
                    u = .{ .section = depth };
                    u.title = try scratch.allocator().dupe(u8, node[0..colon]);
                    u.number = try scratch.allocator().dupe(u8, number);
                    continue;
                }
                if (std.mem.eql(u8, name, "HEAD") and depth == u.section + 1) {
                    u.child = depth;
                    u.into = .heading;
                } else if (oneOf(name, &.{ "CITA", "SECAUTH" })) {
                    u.child = depth;
                    u.into = .credit;
                } else if (oneOf(name, &.{ "TD", "TH" })) u.body.gap();
            },
            .end_element => |e| {
                const name = e.name.qualified;
                if (u.section != 0) {
                    if (u.into == .body and (std.mem.startsWith(u8, name, "P") or std.mem.startsWith(u8, name, "FP") or std.mem.startsWith(u8, name, "HD") or oneOf(name, &.{ "LI", "TR", "EXTRACT" }))) u.body.brk();
                    if (depth == u.section) {
                        try emitEcfr(a, u, part.out.items, sink);
                        u = .{};
                    } else if (depth == u.child) {
                        u.child = 0;
                        u.into = .body;
                    }
                } else if (in_part_head and std.mem.eql(u8, name, "HEAD")) in_part_head = false;
                depth -= 1;
                if (depth == 0) return;
            },
            .text => |t| if (u.section != 0) switch (u.into) {
                .body => try u.body.add(a, t),
                .heading => try u.heading.add(a, t),
                .credit => try u.credit.add(a, t),
            } else if (in_part_head) try part.add(part_arena.allocator(), t),
            .end_of_document => return,
            else => {},
        }
    }
}

fn emitEcfr(a: Allocator, u: Ecfr, part: []const u8, sink: Sink) ReadError!void {
    // The heading begins with the sign and the number, which the citation already has.
    var heading: []const u8 = std.mem.trimStart(u8, u.heading.out.items, " \u{a7}");
    if (std.mem.startsWith(u8, heading, u.number)) heading = heading[u.number.len..];
    heading = std.mem.trim(u8, heading, " .\n");
    if (u.body.out.items.len == 0 and std.mem.indexOf(u8, heading, "[Reserved]") != null) return;
    sink.section(sink.ctx, .{
        .id = try std.fmt.allocPrint(a, "cfr/{s}/{s}", .{ u.title, u.number }),
        .citation = try std.fmt.allocPrint(a, "{s} C.F.R. \u{a7} {s}", .{ u.title, u.number }),
        .heading = heading,
        .code = "code-of-federal-regulations",
        .body = u.body.out.items,
        .history = u.credit.out.items,
        .within = std.mem.trim(u8, part, " \n"),
        .url = try std.fmt.allocPrint(a, "https://www.ecfr.gov/current/title-{s}/section-{s}", .{ u.title, u.number }),
    }) catch |e| return sinkError(e);
}

/// What kind of writing a section is (material.zig).
fn materialOf(s: Section) []const u8 {
    if (std.mem.eql(u8, s.code, "code-of-federal-regulations")) return "material-regulation";
    if (std.mem.eql(u8, s.code, "statutes-at-large")) return "material-session-law";
    if (std.mem.eql(u8, s.code, "federal-rules") or std.mem.eql(u8, s.code, "michigan-court-rules")) return "material-court-rule";
    if (std.mem.startsWith(u8, s.citation, "MCL Article ")) return "material-constitution";
    return "material-statute";
}

/// Which rules an identifier belongs to, as they are cited, and the rule's number.
fn ruleParts(ident: []const u8) ?[2][]const u8 {
    if (!std.mem.startsWith(u8, ident, "/us/usc/")) return null;
    const at = std.mem.lastIndexOf(u8, ident, "/rule") orelse return null;
    const number = ident[at + "/rule".len ..];
    if (number.len == 0 or !std.ascii.isDigit(number[0]) or std.mem.indexOfScalar(u8, number, '/') != null) return null;
    for ([_][2][]const u8{ .{ "/courtRules/Civil/", "Fed. R. Civ. P." }, .{ "/courtRules/Crim/", "Fed. R. Crim. P." }, .{ "/courtRules/App/", "Fed. R. App. P." }, .{ "/courtRules/Evid/", "Fed. R. Evid." } }) |set|
        if (std.mem.indexOf(u8, ident, set[0]) != null) return .{ set[1], number };
    // The Bankruptcy Rules are identified by their part alone: `/us/usc/ptI/rule1002`.
    if (std.mem.startsWith(u8, ident, "/us/usc/pt") or std.mem.startsWith(u8, ident, "/us/usc/rule")) return .{ "Fed. R. Bankr. P.", number };
    return null;
}

fn emitUsc(a: Allocator, u: Uslm, supplemental: bool, sink: Sink) ReadError!void {
    if (ruleParts(u.ident)) |rule| return sink.section(sink.ctx, .{
        .id = try std.fmt.allocPrint(a, "frules/{s}/{s}{s}", .{ rule[0], if (supplemental) "supp/" else "", rule[1] }),
        .citation = try std.fmt.allocPrint(a, "{s} {s}{s}", .{ rule[0], if (supplemental) "Supp. R. " else "", rule[1] }),
        .heading = std.mem.trim(u8, u.heading.out.items, " ."),
        .code = "federal-rules",
        .body = u.body.out.items,
        .history = u.credit.out.items,
        .notes = u.notes.out.items,
        .repealed = u.repealed,
        .url = "https://uscode.house.gov/download/download.shtml",
    }) catch |e| return sinkError(e);
    const parts = uscParts(u.ident) orelse return;
    const title = parts[0];
    const number = parts[1];
    // An appendix title is written `5a` in the identifier and `5 U.S.C. App.` in a citation.
    const appendix = title.len > 1 and title[title.len - 1] == 'a';
    const citation = try std.fmt.allocPrint(a, "{s} U.S.C.{s} \u{a7} {s}", .{ if (appendix) title[0 .. title.len - 1] else title, if (appendix) " App." else "", number });
    var credit = u.credit.out.items;
    if (credit.len > 1 and credit[0] == '(' and credit[credit.len - 1] == ')') credit = credit[1 .. credit.len - 1];
    sink.section(sink.ctx, .{
        .id = try std.fmt.allocPrint(a, "usc/{s}/{s}", .{ title, number }),
        .citation = citation,
        .heading = std.mem.trim(u8, u.heading.out.items, " ."),
        .code = "us-code",
        .body = u.body.out.items,
        .history = credit,
        .notes = u.notes.out.items,
        .repealed = u.repealed,
        .url = try std.fmt.allocPrint(a, "https://uscode.house.gov/view.xhtml?req=granuleid:USC-prelim-title{s}-section{s}&num=0&edition=prelim", .{ title, number }),
    }) catch |e| return sinkError(e);
}

fn sinkError(e: anyerror) ReadError {
    return if (e == error.OutOfMemory) error.OutOfMemory else error.Stopped;
}

/// The character an entity at the start of `s` stands for, and the entity's length; null if it is not one.
fn entity(arena: Allocator, s: []const u8) Allocator.Error!?struct { []const u8, usize } {
    const semi = std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    const name = s[1..semi];
    const named = [_][2][]const u8{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" }, .{ "nbsp", " " } };
    for (named) |n| if (std.mem.eql(u8, name, n[0])) return .{ n[1], semi + 1 };
    if (name.len < 2 or name[0] != '#') return null;
    const hex = name[1] == 'x' or name[1] == 'X';
    const code = std.fmt.parseInt(u21, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return null;
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(code, &buf) catch return null;
    return .{ try arena.dupe(u8, buf[0..len]), semi + 1 };
}

/// The text of the markup that Michigan writes, escaped, inside an element: tags dropped, paragraphs kept.
pub fn plainText(arena: Allocator, markup: []const u8) Allocator.Error![]const u8 {
    var g: Gather = .{};
    var i: usize = 0;
    while (i < markup.len) {
        if (markup[i] == '<') {
            if (std.mem.indexOfScalarPos(u8, markup, i, '>')) |end| {
                const tag = markup[i + 1 .. end];
                if (std.mem.eql(u8, tag, "/P") or std.mem.eql(u8, tag, "/Paragraph")) g.brk() else g.gap();
                // One act after another in a history.
                if (std.mem.eql(u8, tag, "/HistoryData") and std.mem.startsWith(u8, markup[end + 1 ..], "<HistoryData>")) {
                    g.space = false;
                    try g.add(arena, ";");
                    g.space = true;
                }
                i = end + 1;
                continue;
            }
        }
        if (markup[i] == '&') if (try entity(arena, markup[i..])) |found| {
            try g.add(arena, found[0]);
            i += found[1];
            continue;
        };
        // At least one byte, so that a lone `<` or `&` is text and the reading goes on.
        const next = std.mem.indexOfAnyPos(u8, markup, i + 1, "<&") orelse markup.len;
        try g.add(arena, markup[i..next]);
        i = next;
    }
    return g.out.items;
}

const McLevel = struct {
    /// Depth of the element; 0: not inside one.
    depth: usize = 0,
    name: std.ArrayList(u8) = .empty,
    heading: std.ArrayList(u8) = .empty,
};

const McSection = struct {
    depth: usize = 0,
    number: std.ArrayList(u8) = .empty,
    catchline: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    history: std.ArrayList(u8) = .empty,
    repealed: std.ArrayList(u8) = .empty,
};

fn readMcl(gpa: Allocator, scratch: *std.heap.ArenaAllocator, rd: *xml.Reader, sink: Sink) ReadError!void {
    // The act's name outlives the sections read under it.
    var act_arena = std.heap.ArenaAllocator.init(gpa);
    defer act_arena.deinit();
    var depth: usize = 1;
    var act: McLevel = .{};
    var sec: McSection = .{};
    var field: ?*std.ArrayList(u8) = null;
    var field_arena: Allocator = act_arena.allocator();
    var field_depth: usize = 0;
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
        switch (ev) {
            .start_element => |s| {
                depth += 1;
                const name = s.name.qualified;
                if (std.mem.eql(u8, name, "MCLStatuteInfo")) {
                    _ = act_arena.reset(.retain_capacity);
                    act = .{ .depth = depth };
                } else if (std.mem.eql(u8, name, "MCLSectionInfo")) {
                    _ = scratch.reset(.retain_capacity);
                    sec = .{ .depth = depth };
                } else if (sec.depth != 0 and depth == sec.depth + 1) {
                    field = if (std.mem.eql(u8, name, "MCLNumber")) &sec.number else if (std.mem.eql(u8, name, "CatchLine")) &sec.catchline else if (std.mem.eql(u8, name, "BodyText")) &sec.body else if (std.mem.eql(u8, name, "HistoryText")) &sec.history else if (std.mem.eql(u8, name, "Repealed")) &sec.repealed else null;
                    field_arena = scratch.allocator();
                    field_depth = depth;
                } else if (act.depth != 0 and depth == act.depth + 1) {
                    field = if (std.mem.eql(u8, name, "Name")) &act.name else if (std.mem.eql(u8, name, "Heading")) &act.heading else null;
                    field_arena = act_arena.allocator();
                    field_depth = depth;
                }
            },
            .end_element => {
                if (field != null and depth == field_depth) field = null;
                if (depth == sec.depth) {
                    try emitMcl(scratch.allocator(), sec, act, sink);
                    sec = .{};
                } else if (depth == act.depth) act = .{};
                depth -= 1;
                if (depth == 0) return;
            },
            .text => |t| if (field) |f| {
                if (f.items.len < max_section_bytes) try f.appendSlice(field_arena, t);
            },
            .end_of_document => return,
            else => {},
        }
    }
}

fn emitMcl(a: Allocator, sec: McSection, act: McLevel, sink: Sink) ReadError!void {
    const number = std.mem.trim(u8, sec.number.items, " \r\n\t");
    if (number.len == 0) return;
    const name = std.mem.trim(u8, act.name.items, " \r\n\t");
    const heading = std.mem.trim(u8, act.heading.items, " \r\n\t");
    var url: Io.Writer.Allocating = .init(a);
    url.writer.writeAll("https://www.legislature.mi.gov/Laws/MCL?objectName=mcl-") catch return error.OutOfMemory;
    for (number) |c| url.writer.writeByte(if (std.ascii.isAlphanumeric(c)) c else '-') catch return error.OutOfMemory;
    sink.section(sink.ctx, .{
        .id = try std.fmt.allocPrint(a, "mcl/{s}", .{number}),
        .citation = try std.fmt.allocPrint(a, "MCL {s}", .{number}),
        .heading = std.mem.trim(u8, try plainText(a, sec.catchline.items), " ."),
        .code = "michigan-compiled-laws",
        .body = try plainText(a, sec.body.items),
        .history = try plainText(a, sec.history.items),
        .within = if (name.len == 0) "" else try std.fmt.allocPrint(a, "{s}{s}{s}", .{ name, if (heading.len > 0) ": " else "", heading }),
        .repealed = std.mem.eql(u8, std.mem.trim(u8, sec.repealed.items, " \r\n\t"), "true"),
        .url = url.written(),
    }) catch |e| return sinkError(e);
}

// ------------------------------------------------------------------ the run

const release_prefix = "xml_uscAll@";

/// Congress and law number of `xml_uscAll@119-162not155.zip`.
fn releaseOf(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, release_prefix)) return null;
    var it = std.mem.tokenizeAny(u8, name[release_prefix.len..], "-.");
    const congress = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const rest = it.next() orelse return null;
    var digits: usize = 0;
    while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
    const law = std.fmt.parseInt(u32, rest[0..digits], 10) catch return null;
    return (@as(u64, congress) << 32) | law;
}

fn nameLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The files to read, in order: every `.xml` and `.zip`, but of the releases of the whole code only the newest.
fn chooseFiles(arena: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    var newest: ?[]const u8 = null;
    for (names) |n| if (releaseOf(n)) |r| {
        if (newest == null or r > releaseOf(newest.?).? or (r == releaseOf(newest.?).? and nameLess({}, newest.?, n))) newest = n;
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |n| {
        if (releaseOf(n) != null and !std.mem.eql(u8, n, newest.?)) continue;
        try out.append(arena, n);
    }
    std.mem.sort([]const u8, out.items, {}, nameLess);
    return out.items;
}

const court_rules_url = "https://www.courts.michigan.gov/siteassets/rules-instructions-administrative-orders/michigan-court-rules/michigan-court-rules.pdf";

/// The rules of a Michigan Court Rules PDF, one section each. Any other PDF is a bad file.
fn courtRules(arena: Allocator, io: Io, path: []const u8, sink: Sink) ReadError!void {
    const r = std.process.run(arena, io, .{
        .argv = &.{ "pdftotext", "-layout", "-enc", "UTF-8", path, "-" },
        .stdout_limit = .limited(32 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(300), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
    const rules = courtrules.parse(arena, r.stdout) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
    for (rules) |rule| {
        sink.section(sink.ctx, .{
            .id = try std.fmt.allocPrint(arena, "mcr/{s}", .{rule.number}),
            .citation = try std.fmt.allocPrint(arena, "MCR {s}", .{rule.number}),
            .heading = rule.heading,
            .code = "michigan-court-rules",
            .body = rule.body,
            .within = if (rule.chapter.len == 0) "Michigan Court Rules" else try std.fmt.allocPrint(arena, "Michigan Court Rules, {s} (updated {s})", .{ rule.chapter, rule.updated }),
            .url = try std.fmt.allocPrint(arena, "{s}#page={d}", .{ court_rules_url, rule.page }),
        }) catch |e| return sinkError(e);
    }
}

pub const StatutesConnector = struct {
    gpa: Allocator,
    io: Io,
    name: []const u8,
    path: []const u8,
    checkpoint_buf: [256]u8 = undefined,

    pub fn init(gpa: Allocator, io: Io, source: config.Source) Allocator.Error!StatutesConnector {
        const name = try gpa.dupe(u8, source.name);
        errdefer gpa.free(name);
        return .{ .gpa = gpa, .io = io, .name = name, .path = try gpa.dupe(u8, source.optionString("path").?) };
    }

    pub fn deinit(self: *StatutesConnector) void {
        self.gpa.free(self.name);
        self.gpa.free(self.path);
        self.* = undefined;
    }

    pub fn connector(self: *StatutesConnector) api.Connector {
        return .{ .ptr = self, .vtable = &.{ .info = info, .run = run } };
    }

    fn info(_: *anyopaque) api.Info {
        return .{ .kind = kind, .requires_network = false, .resumable = true };
    }

    const Submit = struct {
        self: *StatutesConnector,
        sink: api.Sink,
        control: *api.Control,
        arena: std.heap.ArenaAllocator,

        fn section(ctx: *anyopaque, s: Section) anyerror!void {
            const sub: *Submit = @ptrCast(@alignCast(ctx));
            if (sub.control.isCancelled()) return error.Stopped;
            _ = sub.arena.reset(.retain_capacity);
            const a = sub.arena.allocator();
            var tags: std.ArrayList(doc.Extra) = .empty;
            try tags.appendSlice(a, &.{ .{ .key = "citation", .value = s.citation }, .{ .key = "tag", .value = s.code } });
            try tags.append(a, .{ .key = "tag", .value = materialOf(s) });
            if (s.repealed) try tags.append(a, .{ .key = "tag", .value = "repealed" });
            try tags.append(a, .{ .key = "no_site_limit", .value = "true" });
            sub.sink.submit(.{
                .connector = sub.self.name,
                .source_id = s.id,
                .source_dataset = if (std.mem.eql(u8, s.code, "us-code")) "United States Code" else if (std.mem.eql(u8, s.code, "michigan-court-rules")) "Michigan Court Rules" else if (std.mem.eql(u8, s.code, "federal-rules")) "Federal Rules (U.S. Code appendices)" else if (std.mem.eql(u8, s.code, "statutes-at-large")) "Public Laws and Statutes at Large" else if (std.mem.eql(u8, s.code, "code-of-federal-regulations")) "Code of Federal Regulations (eCFR)" else "Michigan Compiled Laws",
                .canonical_url = s.url,
                .title = try std.fmt.allocPrint(a, "{s}. {s}{s}", .{ s.citation, s.heading, if (s.repealed) " (repealed)" else "" }),
                .text = try markdown(a, s),
                .language = "en",
                .content_type = "text/markdown",
                .extra = tags.items,
            }) catch |e| switch (e) {
                error.Rejected => return,
                else => return e,
            };
            _ = sub.control.submitted.fetchAdd(1, .monotonic);
        }
    };

    fn run(ptr: *anyopaque, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8) api.RunError!api.Outcome {
        const self: *StatutesConnector = @ptrCast(@alignCast(ptr));
        var run_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer run_arena.deinit();
        const a = run_arena.allocator();
        var root = Io.Dir.cwd().openDir(self.io, self.path, .{ .iterate = true }) catch return error.InvalidSource;
        defer root.close(self.io);
        var found: std.ArrayList([]const u8) = .empty;
        var it = root.iterate();
        while (it.next(self.io) catch return error.InvalidSource) |e| {
            if (e.kind == .file and (std.mem.endsWith(u8, e.name, ".xml") or std.mem.endsWith(u8, e.name, ".zip") or std.mem.endsWith(u8, e.name, ".pdf"))) try found.append(a, try a.dupe(u8, e.name));
        }
        govinfoFiles(a, self.io, root, "", 0, &found) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidSource;
        std.mem.sort([]const u8, found.items, {}, struct {
            fn before(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.before);
        const files = try chooseFiles(a, found.items);

        var file_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer file_arena.deinit();
        var part_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer part_arena.deinit();
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var submit: Submit = .{ .self = self, .sink = sink, .control = control, .arena = .init(self.gpa) };
        defer submit.arena.deinit();
        const out: Sink = .{ .ctx = &submit, .section = Submit.section };

        // The last file finished.
        var done: ?[]const u8 = if (resume_from) |r| try a.dupe(u8, r) else null;
        // Resume after the checkpoint's file. One that is no longer among the files (a newer release has arrived)
        // means reading them all: release numbers do not sort as text.
        const start: usize = if (resume_from) |r| for (files, 0..) |name, i| {
            if (std.mem.eql(u8, name, r)) break i + 1;
        } else 0 else 0;
        for (files, 0..) |name, i| {
            control.setProgress(i, files.len);
            if (i < start) continue;
            if (control.isCancelled()) return .{ .interrupted = true, .checkpoint = done };
            _ = file_arena.reset(.retain_capacity);
            const fa = file_arena.allocator();
            if (std.mem.endsWith(u8, name, ".zip")) {
                const file = root.openFile(self.io, name, .{}) catch {
                    control.rejectAt(.unreadable, name);
                    continue;
                };
                defer file.close(self.io);
                var zip: ziparchive.Archive = undefined;
                zip.openUpTo(fa, self.io, file, max_zip_entries) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    control.rejectAt(.unreadable, name);
                    continue;
                };
                for (zip.entries) |entry| {
                    if (!std.mem.endsWith(u8, entry.name, ".xml")) continue;
                    _ = part_arena.reset(.free_all);
                    const what = try std.fmt.allocPrint(fa, "{s}/{s}", .{ name, entry.name });
                    const bytes = zip.readEntry(part_arena.allocator(), entry, max_file_bytes) catch |e| {
                        if (e == error.OutOfMemory) return error.OutOfMemory;
                        control.rejectAt(.unreadable, what);
                        continue;
                    };
                    read(self.gpa, &scratch, bytes, out) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Stopped => return .{ .interrupted = true, .checkpoint = done },
                        error.BadFile => control.rejectAt(.unreadable, what),
                    };
                }
            } else if (std.mem.endsWith(u8, name, ".pdf")) {
                _ = part_arena.reset(.free_all);
                const pa = part_arena.allocator();
                const full = try std.fmt.allocPrint(fa, "{s}/{s}", .{ self.path, name });
                courtRules(pa, self.io, full, out) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Stopped => return .{ .interrupted = true, .checkpoint = done },
                    error.BadFile => control.rejectAt(.unreadable, name),
                };
            } else {
                _ = part_arena.reset(.free_all);
                const bytes = root.readFileAlloc(self.io, name, part_arena.allocator(), .limited(max_file_bytes)) catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    control.rejectAt(.unreadable, name);
                    continue;
                };
                read(self.gpa, &scratch, bytes, out) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Stopped => return .{ .interrupted = true, .checkpoint = done },
                    error.BadFile => control.rejectAt(.unreadable, name),
                };
            }
            done = std.fmt.bufPrint(&self.checkpoint_buf, "{s}", .{name}) catch null;
            if (done) |d| sink.checkpoint(d) catch return .{ .interrupted = true, .checkpoint = done };
        }
        control.setProgress(files.len, files.len);
        return .{};
    }
};

const testing = std.testing;

const Collect = struct {
    arena: Allocator,
    texts: std.ArrayList([]const u8) = .empty,
    urls: std.ArrayList([]const u8) = .empty,

    fn section(ctx: *anyopaque, s: Section) anyerror!void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        try self.texts.append(self.arena, try self.arena.dupe(u8, try markdown(self.arena, s)));
        try self.urls.append(self.arena, try self.arena.dupe(u8, s.url));
    }
};

fn readAll(a: Allocator, bytes: []const u8) !Collect {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var got: Collect = .{ .arena = a };
    try read(testing.allocator, &scratch, bytes, .{ .ctx = &got, .section = Collect.section });
    return got;
}

test "a U.S. Code section keeps its number, its subsections and its notes apart" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const got = try readAll(ar.allocator(),
        \\<?xml version="1.0"?><uscDoc><main><title identifier="/us/usc/t18">
        \\<toc><section identifier="/us/usc/t18/s9">no</section></toc>
        \\<section identifier="/us/usc/t18/s4"><num value="4">§ 4.</num><heading> Misprision of felony</heading>
        \\<subsection><num>(a)</num><content><p>Whoever conceals <ref href="x">a felony</ref> is guilty.</p></content></subsection>
        \\<subsection><num>(b)</num><content>Fined.</content></subsection>
        \\<sourceCredit>(June 25, 1948.)</sourceCredit>
        \\<notes><note><heading>Amendments</heading><p>Amended 1994.</p><quotedContent><section identifier="/us/usc/t18/s99">old words</section></quotedContent></note></notes>
        \\</section></title></main></uscDoc>
    );
    try testing.expectEqual(@as(usize, 1), got.texts.items.len);
    try testing.expectEqualStrings(
        "# 18 U.S.C. \u{a7} 4. Misprision of felony\n\n(a) Whoever conceals a felony is guilty.\n\n(b) Fined.\n\n" ++
            "History: June 25, 1948.\n\n## Notes (the editors' words, not the law)\n\nAmendments\n\nAmended 1994.\n\nold words\n",
        got.texts.items[0],
    );
    try testing.expect(std.mem.indexOf(u8, got.urls.items[0], "title18-section4&") != null);
}

test "a Michigan section keeps its act, its catch line and the text of its escaped markup" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const got = try readAll(ar.allocator(),
        \\<MCLChapterInfo><Name>750</Name><MCLDocumentInfoCollection><MCLStatuteInfo><Name>Act 328 of 1931</Name><Heading>PENAL CODE</Heading>
        \\<MCLDocumentInfoCollection><MCLSectionInfo><Repealed>false</Repealed>
        \\<HistoryText>&lt;HistoryData&gt;1931, Act 328&lt;/HistoryData&gt;</HistoryText>
        \\<History><HistoryInfo><Number>999</Number></HistoryInfo></History>
        \\<MCLNumber>750.1</MCLNumber><CatchLine>Short title.</CatchLine>
        \\<BodyText>&lt;Section-Number&gt;Sec. 1.&lt;/Section-Number&gt;&lt;Paragraph&gt;&lt;P&gt;Cited as "The Code" &amp;amp; so on.&lt;/P&gt;&lt;/Paragraph&gt;</BodyText>
        \\</MCLSectionInfo></MCLDocumentInfoCollection></MCLStatuteInfo></MCLDocumentInfoCollection></MCLChapterInfo>
    );
    try testing.expectEqual(@as(usize, 1), got.texts.items.len);
    try testing.expectEqualStrings(
        "# MCL 750.1. Short title\n\nAct 328 of 1931: PENAL CODE\n\nSec. 1. Cited as \"The Code\" & so on.\n\nHistory: 1931, Act 328\n\n",
        got.texts.items[0],
    );
    try testing.expect(std.mem.endsWith(u8, got.urls.items[0], "mcl-750-1"));
}

test "entities and stray marks in the escaped markup are read, and never stall it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("\u{a7} 1 & 2 &bogus; a < b &", try plainText(a, "&#167; 1 &#x26; 2 &bogus; a < b &"));
    try testing.expectEqualStrings("1931, Act 328; CL 1948", try plainText(a, "<HistoryData>1931, Act 328</HistoryData><HistoryData>CL 1948</HistoryData>"));
}

test "of several releases of the whole code only the newest is read; other files are refused" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = try chooseFiles(a, &.{ "xml_uscAll@119-154.zip", "xml_uscAll@119-162not155.zip", "Chapter 1.xml" });
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("xml_uscAll@119-162not155.zip", got[1]);
    try testing.expectError(error.BadFile, readAll(a, "<html></html>"));
    try testing.expectError(error.BadFile, readAll(a, "<uscDoc><main>"));
}

test "the federal rules in the appendices are known by their identifiers" {
    try std.testing.expectEqualStrings("Fed. R. Civ. P.", ruleParts("/us/usc/t28a/courtRules/Civil/rule12").?[0]);
    try std.testing.expectEqualStrings("4.1", ruleParts("/us/usc/t28a/courtRules/Civil/rule4.1").?[1]);
    try std.testing.expectEqualStrings("Fed. R. Bankr. P.", ruleParts("/us/usc/ptI/rule1002").?[0]);
    try std.testing.expect(ruleParts("/us/usc/t28a/courtRules/Civil/rule12/a") == null);
    try std.testing.expect(ruleParts("/us/usc/t18/s4") == null);
}

test "supplemental rules do not take the Civil Rules' places" {
    const Got = struct {
        var citations: [4][]const u8 = undefined;
        var n: usize = 0;
        fn section(_: *anyopaque, s: Section) anyerror!void {
            citations[n] = try std.testing.allocator.dupe(u8, s.citation);
            n += 1;
        }
    };
    const rule = "<courtRule identifier=\"/us/usc/t28a/courtRules/Civil/rule2\"><num value=\"2\">Rule 2.</num><heading> One</heading><content>words</content></courtRule>";
    var ctx: u8 = 0;
    Got.n = 0;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    try read(std.testing.allocator, &scratch, "<uscDoc><main>" ++ rule ++ rule ++ "</main></uscDoc>", .{ .ctx = &ctx, .section = Got.section });
    defer for (Got.citations[0..Got.n]) |c| std.testing.allocator.free(c);
    try std.testing.expectEqualStrings("Fed. R. Civ. P. 2", Got.citations[0]);
    try std.testing.expectEqualStrings("Fed. R. Civ. P. Supp. R. 2", Got.citations[1]);
}

test "an eCFR section is cited by its title and number, under its part" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const got = try readAll(ar.allocator(),
        \\<?xml version="1.0"?><DLPSTEXTCLASS><TEXT><DIV5 N="1910" TYPE="PART"><HEAD>PART 1910—STANDARDS</HEAD>
        \\<DIV8 N="§ 1910.134" NODE="29:5.1.1.1.8.9" TYPE="SECTION"><HEAD>§ 1910.134   Respiratory protection.</HEAD>
        \\<P>(a) <I>Permissible practice.</I> Control of disease.</P><P>(b) Definitions.</P>
        \\<CITA TYPE="N">[63 FR 1270, Jan. 8, 1998]</CITA></DIV8>
        \\<DIV8 N="§ 1910.135" NODE="29:5.1.1.1.8.10" TYPE="SECTION"><HEAD>§ 1910.135 [Reserved]</HEAD></DIV8>
        \\</DIV5></TEXT></DLPSTEXTCLASS>
    );
    try testing.expectEqual(@as(usize, 1), got.texts.items.len);
    const text = got.texts.items[0];
    for ([_][]const u8{ "29 C.F.R. § 1910.134", "Respiratory protection", "(a) Permissible practice. Control of disease.\n", "63 FR 1270", "PART 1910" }) |want|
        try testing.expect(std.mem.indexOf(u8, text, want) != null);
    try testing.expectEqualStrings("https://www.ecfr.gov/current/title-29/section-1910.134", got.urls.items[0]);
}

test "a session law is cited by its public law number and its page of the Statutes at Large" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const got = try readAll(ar.allocator(),
        \\<?xml version="1.0"?><statutesAtLarge xmlns:dc="http://purl.org/dc/elements/1.1/"><meta><dc:title>Volume</dc:title></meta><collection><component><pLaw>
        \\<meta><dc:title>Public Law 99–241: To delay the referendum.</dc:title><citableAs>Public Law 99–241</citableAs><citableAs>100 Stat. 3</citableAs><approvedDate>1986-01-30</approvedDate><congress>99</congress></meta>
        \\<preface><page>100 STAT. 3</page></preface>
        \\<main><longTitle><officialTitle>To delay the referendum.</officialTitle><sidenote><p>Jan. 30, 1986</p></sidenote></longTitle>
        \\<section><content>That section 317(d) is amended.</content></section></main></pLaw></component></collection></statutesAtLarge>
    );
    try testing.expectEqual(@as(usize, 1), got.texts.items.len);
    const text = got.texts.items[0];
    for ([_][]const u8{ "Pub. L. 99-241 (100 Stat. 3)", "To delay the referendum", "That section 317(d) is amended.", "Approved 1986-01-30" }) |want|
        try testing.expect(std.mem.indexOf(u8, text, want) != null);
    try testing.expect(std.mem.indexOf(u8, text, "100 STAT. 3") == null);
    for ([_][]const u8{ "STATUTE-9.xml", "PLAW-119-public.zip", "ECFR-title7.xml" }) |name| try testing.expect(isGovinfoFile(name));
    try testing.expect(!isGovinfoFile("STATUTE-100-graphics.zip"));
}
