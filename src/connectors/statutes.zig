//! The statutes connector: indexes codes of law from a local folder, one document for each section, so that an answer
//! can cite the section. It reads two published forms and never uses the network:
//!
//!   * the U.S. Code in USLM XML, as uscode.house.gov offers it (`xml_uscAll@RELEASE.zip`, one `uscNN.xml` a title);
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
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
        const a = scratch.allocator();
        switch (ev) {
            .start_element => |s| {
                depth += 1;
                const name = s.name.qualified;
                if (u.section == 0) {
                    if (u.outside == 0 and oneOf(name, &.{ "note", "notes", "quotedContent", "toc" })) u.outside = depth;
                    if (u.outside == 0 and std.mem.eql(u8, name, "section")) {
                        const ident = attribute(s.attributes, "identifier") orelse "";
                        if (uscParts(ident) == null) continue;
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
                        try emitUsc(a, u, sink);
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

fn emitUsc(a: Allocator, u: Uslm, sink: Sink) ReadError!void {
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
            if (s.repealed) try tags.append(a, .{ .key = "tag", .value = "repealed" });
            try tags.append(a, .{ .key = "no_site_limit", .value = "true" });
            sub.sink.submit(.{
                .connector = sub.self.name,
                .source_id = s.id,
                .source_dataset = if (std.mem.eql(u8, s.code, "us-code")) "United States Code" else if (std.mem.eql(u8, s.code, "michigan-court-rules")) "Michigan Court Rules" else "Michigan Compiled Laws",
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
