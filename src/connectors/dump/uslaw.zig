//! United States federal law as published in XML (docs/decisions/0085): the United States Code (USLM), the
//! electronic and annual Code of Federal Regulations, the Federal Register, and the USLM statute collections
//! (public and private laws, statute compilations, Statutes at Large). One document per section, rule or notice;
//! the root element says which schema a file is. Pure: it reads bytes and calls the sink, no I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const xmlzig = @import("xmlzig");
const doc = @import("../../document.zig");
const cap = @import("cap.zig");
const citations = @import("../../citations.zig");
const mcl = @import("mcl.zig");

pub const Step = enum { ok, stopped, out_of_memory };
pub const Error = error{ OutOfMemory, Stopped, Malformed, UnknownSchema, Michigan };

const Schema = enum { usc, ecfr, cfr, fedreg, uslm };

/// What an element is to the reader.
const Kind = enum {
    plain,
    /// Becomes a document.
    unit,
    /// A whole law of a statute collection: a document per section, or one if it has none.
    law,
    /// Quoted or editorial matter: sections inside it are not documents of their own.
    quoted,
    /// Neither text nor fields are taken from it.
    skip,
};

const Frame = struct {
    name: []const u8,
    kind: Kind,
    /// The number and heading of a container, for the path written above each of its sections.
    label: std.ArrayList(u8) = .empty,
};

/// The fields collected for the unit or law being read.
const Fields = struct {
    num: std.ArrayList(u8) = .empty,
    heading: std.ArrayList(u8) = .empty,
    agency: std.ArrayList(u8) = .empty,
    frdoc: std.ArrayList(u8) = .empty,
    cite: std.ArrayList(u8) = .empty,
    date: std.ArrayList(u8) = .empty,
    number: std.ArrayList(u8) = .empty,
};

const Section = struct { start: usize, end: usize, num: []const u8, heading: []const u8, crumbs: []const u8 };

/// Text with runs of white space made one space and block elements made paragraphs.
const Text = struct {
    out: std.ArrayList(u8) = .empty,
    space: bool = false,
    brk: bool = false,

    fn add(self: *Text, a: Allocator, s: []const u8) Allocator.Error!void {
        for (s) |c| {
            if (c == ' ' or c == '\n' or c == '\r' or c == '\t') {
                self.space = true;
                continue;
            }
            if (self.out.items.len > 0) {
                if (self.brk) try self.out.appendSlice(a, "\n\n") else if (self.space) try self.out.append(a, ' ');
            }
            self.brk = false;
            self.space = false;
            try self.out.append(a, c);
        }
    }
};

const block_names = std.StaticStringMap(void).initComptime(.{
    .{"p"},          .{"P"},         .{"FP"},           .{"FP-1"},          .{"FP-2"},         .{"FP-DASH"},
    .{"heading"},    .{"HEAD"},      .{"HD"},           .{"section"},       .{"subsection"},   .{"paragraph"},
    .{"subparagraph"}, .{"clause"},  .{"subclause"},    .{"item"},          .{"level"},        .{"chapeau"},
    .{"continuation"}, .{"note"},    .{"notes"},        .{"sourceCredit"},  .{"CITA"},         .{"SECTNO"},
    .{"SUBJECT"},    .{"AUTH"},      .{"SOURCE"},       .{"EXTRACT"},       .{"NOTE"},         .{"ROW"},
    .{"TR"},         .{"tr"},        .{"AGENCY"},       .{"SUBAGY"},        .{"AGY"},          .{"ACT"},
    .{"SUM"},        .{"EFFDATE"},   .{"FURINF"},       .{"longTitle"},     .{"officialTitle"}, .{"enactingFormula"},
    .{"proviso"},    .{"action"},    .{"DATED"},        .{"SIG"},           .{"FTNT"},         .{"MEMO"},
});

/// Page breaks, tables of contents, margin notes and graphics.
const skip_names = std.StaticStringMap(void).initComptime(.{
    .{"meta"},     .{"page"},     .{"toc"},      .{"CONTENTS"}, .{"CFRTOC"},  .{"PRTPAGE"}, .{"sidenote"},
    .{"GPH"},      .{"GID"},      .{"BILCOD"},   .{"HEADER"},   .{"FMTR"},    .{"centerRunningHead"},
});

const cell_names = std.StaticStringMap(void).initComptime(.{ .{"ENT"}, .{"TD"}, .{"TH"}, .{"td"}, .{"th"}, .{"column"}, .{"HED"} });

fn isLaw(name: []const u8) bool {
    for ([_][]const u8{ "pLaw", "statuteCompilation", "presidentialDoc", "resolution" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn isUnit(schema: Schema, name: []const u8, type_attr: []const u8) bool {
    const names: []const []const u8 = switch (schema) {
        .usc => &.{ "section", "courtRule", "reorganizationPlan" },
        .ecfr => return (std.mem.eql(u8, name, "DIV8") and std.mem.eql(u8, type_attr, "SECTION")) or
            (std.mem.eql(u8, name, "DIV9") and std.mem.eql(u8, type_attr, "APPENDIX")),
        .cfr => &.{ "SECTION", "APPENDIX" },
        .fedreg => &.{ "RULE", "PRORULE", "NOTICE", "PRESDOCU" },
        .uslm => &.{"section"},
    };
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn attr(attrs: []const xmlzig.Attribute, name: []const u8) []const u8 {
    for (attrs) |x| if (std.mem.eql(u8, x.name.qualified, name)) return x.value;
    return "";
}

/// Without the white space, punctuation and dashes around it. Whole characters only: a dash is three bytes, and
/// its bytes are also parts of quotation marks.
fn trim(s: []const u8) []const u8 {
    const ascii = " \t\r\n.,:;-";
    var t = s;
    while (true) {
        const before = t.len;
        t = std.mem.trim(u8, t, ascii);
        for ([_][]const u8{ "—", "–" }) |dash| {
            if (std.mem.startsWith(u8, t, dash)) t = t[dash.len..];
            if (std.mem.endsWith(u8, t, dash)) t = t[0 .. t.len - dash.len];
        }
        if (t.len == before) return t;
    }
}

/// A number without the section mark before it.
fn unmarked(s: []const u8) []const u8 {
    var t = s;
    while (true) {
        if (std.mem.startsWith(u8, t, "§")) t = t["§".len..] else if (std.mem.startsWith(u8, t, " ")) t = t[1..] else return t;
    }
}

/// At most `max` bytes of `s`, ending at a character's end.
fn clip(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

/// The part of `path` after the last `/`, without the extension.
fn stem(path: []const u8) []const u8 {
    return std.fs.path.stem(path);
}

/// The four digits after `prefix` in `name`, as in `CFR-2011-title8-vol1` and `FR-2013-01-02`.
fn yearAfter(name: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, prefix) or name.len < prefix.len + 4) return null;
    const y = name[prefix.len..][0..4];
    for (y) |c| if (!std.ascii.isDigit(c)) return null;
    return y;
}

fn digitsAfter(s: []const u8, marker: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, s, marker) orelse return "";
    const rest = s[at + marker.len ..];
    var n: usize = 0;
    while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
    return rest[0..n];
}

/// The number in `[FR Doc. 2012–31500 Filed 1–2–13; 8:45 am]`, with a plain hyphen.
fn documentNumber(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const at = std.mem.indexOf(u8, s, "Doc.") orelse return "";
    var rest = std.mem.trimStart(u8, s[at + 4 ..], " ");
    if (std.mem.indexOfAny(u8, rest, " ;]")) |end| rest = rest[0..end];
    const out = try std.mem.replaceOwned(u8, a, rest, "–", "-");
    return if (out.len > 40) "" else out;
}

pub fn Reader(comptime Sink: type) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        sink: Sink,
        /// The name of the file or ZIP entry, without folders.
        file: []const u8,
        max_text: usize,

        schema: Schema = .uslm,
        /// Lives as long as the file: frames, the law being read, ids already used.
        keep: std.heap.ArenaAllocator,
        /// Lives as long as one unit.
        item: std.heap.ArenaAllocator,
        frames: std.ArrayList(Frame) = .empty,
        seen: std.StringHashMapUnmanaged(u32) = .empty,

        /// Depth of the unit and law frames being read; 0 is none.
        unit_at: usize = 0,
        law_at: usize = 0,
        skip_at: usize = 0,
        unit_type: []const u8 = "",
        identifier: []const u8 = "",
        n_attr: []const u8 = "",
        fields: Fields = .{},
        law_fields: Fields = .{},
        text: Text = .{},
        sections: std.ArrayList(Section) = .empty,
        /// References to the U.S. Code marked in the current unit or law, with where in its text they stand.
        refs: std.ArrayList(struct { at: usize, cite: []const u8 }) = .empty,
        ordinal: u32 = 0,
        laws: u32 = 0,
        /// The field the text now being read goes to, and the depth of its element.
        field: ?*std.ArrayList(u8) = null,
        field_at: usize = 0,
        field_alloc: Allocator = undefined,
        title_number: []const u8 = "",
        release: []const u8 = "",
        documents: u32 = 0,
        /// A section's number was the last thing read, so its heading stays on the line.
        after_num: bool = false,
        pending_title: ?*std.ArrayList(u8) = null,
        pending_release: ?*std.ArrayList(u8) = null,

        /// Reads one XML file. `sink.document(d)` gets each document; `sink.tooLarge(id)` each one over `max_text`.
        pub fn run(gpa: Allocator, sink: Sink, file: []const u8, bytes: []const u8, max_text: usize) Error!u32 {
            var self: Self = .{ .gpa = gpa, .sink = sink, .file = file, .max_text = max_text, .keep = .init(gpa), .item = .init(gpa) };
            defer self.keep.deinit();
            defer self.item.deinit();
            var src: Io.Reader = .fixed(bytes);
            var rd = xmlzig.Reader.init(gpa, &src, .{ .namespaces = false, .doctype = .reject, .max_token_bytes = 64 * 1024 * 1024 }, null);
            defer rd.deinit();
            while (true) {
                const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Malformed;
                switch (ev) {
                    .start_element => |s| try self.start(s.name.qualified, s.attributes),
                    .end_element => try self.end(),
                    .text, .cdata => |t| try self.characters(t),
                    .end_of_document => break,
                    else => {},
                }
            }
            return self.documents;
        }

        /// The memory and text that what is read now belongs to, if it is part of a document.
        fn reading(self: *Self) ?Allocator {
            if (self.skip_at != 0) return null;
            if (self.law_at != 0) return self.keep.allocator();
            if (self.unit_at != 0) return self.item.allocator();
            return null;
        }

        fn start(self: *Self, raw_name: []const u8, attrs: []const xmlzig.Attribute) Error!void {
            const keep = self.keep.allocator();
            const name = try keep.dupe(u8, raw_name);
            const depth = self.frames.items.len + 1;
            if (depth == 1) {
                // Another schema altogether, read by mcl.zig.
                if (std.mem.eql(u8, name, "MCLChapterInfo")) return error.Michigan;
                const roots = [_]struct { []const u8, Schema }{
                    .{ "uscDoc", .usc },          .{ "DLPSTEXTCLASS", .ecfr }, .{ "CFRDOC", .cfr },          .{ "FEDREG", .fedreg },
                    .{ "statuteCompilation", .uslm }, .{ "pLaw", .uslm },       .{ "statutesAtLarge", .uslm },
                };
                self.schema = for (roots) |r| {
                    if (std.mem.eql(u8, name, r[0])) break r[1];
                } else return error.UnknownSchema;
            }
            var kind: Kind = .plain;
            const type_attr = attr(attrs, "TYPE");
            if (std.mem.eql(u8, name, "quotedContent") or std.mem.eql(u8, name, "note")) kind = .quoted;
            if (self.schema == .uslm and self.law_at == 0 and isLaw(name)) kind = .law;
            var quoted = false;
            for (self.frames.items) |f| {
                if (f.kind == .quoted) quoted = true;
            }
            const in_law = self.schema != .uslm or self.law_at != 0;
            if (self.unit_at == 0 and self.skip_at == 0 and !quoted and in_law and isUnit(self.schema, name, type_attr)) kind = .unit;
            // What the meta block and the title page say is read by name below, although their text is skipped.
            try self.metadata(name, attrs, depth);
            if (self.skip_at == 0 and skip_names.has(name)) kind = .skip;
            try self.frames.append(keep, .{ .name = name, .kind = kind });
            switch (kind) {
                .law => {
                    self.law_at = depth;
                    self.law_fields = .{};
                    self.text = .{};
                    self.sections = .empty;
                    self.refs = .empty;
                },
                .unit => {
                    _ = self.item.reset(.retain_capacity);
                    self.unit_at = depth;
                    self.fields = .{};
                    if (self.law_at == 0) {
                        self.text = .{};
                        self.refs = .empty;
                    }
                    self.unit_type = name;
                    self.identifier = try self.item.allocator().dupe(u8, attr(attrs, "identifier"));
                    self.n_attr = try self.item.allocator().dupe(u8, attr(attrs, "N"));
                    self.ordinal += 1;
                    if (self.law_at != 0) {
                        self.text.brk = true;
                        try self.sections.append(keep, .{ .start = self.text.out.items.len, .end = 0, .num = "", .heading = "", .crumbs = try self.crumbs(keep) });
                    }
                },
                .skip => self.skip_at = depth,
                else => {},
            }
            if (std.mem.eql(u8, name, "ref") and self.reading() != null) {
                var buf: [64]u8 = undefined;
                if (citations.fromUslmHref(&buf, attr(attrs, "href"))) |c| {
                    // Kept as long as the text they stand in.
                    const owner = self.reading().?;
                    try self.refs.append(keep, .{ .at = self.text.out.items.len, .cite = try owner.dupe(u8, c) });
                }
            }
            const same_line = self.after_num and (std.mem.eql(u8, name, "heading") or std.mem.eql(u8, name, "SUBJECT"));
            if (self.reading() != null and block_names.has(name) and !same_line) self.text.brk = true;
            if (self.reading() != null and cell_names.has(name)) self.text.space = true;
            try self.fieldStart(name, depth);
        }

        fn metadata(self: *Self, name: []const u8, attrs: []const xmlzig.Attribute, depth: usize) Error!void {
            const keep = self.keep.allocator();
            if (self.law_at != 0 and std.mem.eql(u8, name, "approvedDate") and self.law_fields.date.items.len == 0)
                try self.law_fields.date.appendSlice(keep, attr(attrs, "date"));
            var target: ?*std.ArrayList(u8) = null;
            var scratch: *std.ArrayList(u8) = undefined;
            const parent: []const u8 = if (self.frames.items.len > 0) self.frames.items[self.frames.items.len - 1].name else "";
            if (self.law_at != 0 and std.mem.eql(u8, parent, "meta")) {
                if (std.mem.eql(u8, name, "dc:title")) target = &self.law_fields.heading;
                if (std.mem.eql(u8, name, "citableAs")) target = &self.law_fields.cite;
                if (std.mem.eql(u8, name, "dc:date")) target = &self.law_fields.date;
                if (std.mem.eql(u8, name, "docNumber")) target = &self.law_fields.number;
            }
            const usc_release = self.schema == .usc and std.mem.eql(u8, name, "docPublicationName") and self.release.len == 0;
            const ecfr_title = self.schema == .ecfr and std.mem.eql(u8, name, "IDNO") and std.mem.eql(u8, attr(attrs, "TYPE"), "title");
            const ecfr_date = self.schema == .ecfr and std.mem.eql(u8, name, "AMDDATE") and self.release.len == 0;
            if (usc_release or ecfr_title or ecfr_date) {
                scratch = try keep.create(std.ArrayList(u8));
                scratch.* = .empty;
                target = scratch;
                if (ecfr_title) self.pending_title = scratch else self.pending_release = scratch;
            }
            if (target) |t| if (t.items.len == 0 and self.field == null) {
                self.field = t;
                self.field_at = depth;
                self.field_alloc = keep;
            };
        }

        /// Starts collecting the number, heading or other field that this element holds.
        fn fieldStart(self: *Self, name: []const u8, depth: usize) Error!void {
            if (self.field != null or self.skip_at != 0 or depth < 2) return;
            const eq = std.mem.eql;
            const parent = &self.frames.items[self.frames.items.len - 2];
            const is_num = eq(u8, name, "num") or eq(u8, name, "SECTNO");
            const is_heading = eq(u8, name, "heading") or eq(u8, name, "HEAD") or eq(u8, name, "HD") or eq(u8, name, "SUBJECT") or eq(u8, name, "RESERVED");
            if (self.unit_at != 0) {
                const item = self.item.allocator();
                var target: ?*std.ArrayList(u8) = null;
                if (self.schema == .fedreg) {
                    if (eq(u8, name, "SUBJECT") or (eq(u8, self.unit_type, "PRESDOCU") and eq(u8, name, "HD"))) target = &self.fields.heading;
                    if (eq(u8, name, "AGENCY")) target = &self.fields.agency;
                    if (eq(u8, name, "FRDOC")) target = &self.fields.frdoc;
                } else if (depth == self.unit_at + 1) {
                    if (is_num) target = &self.fields.num;
                    if (is_heading) target = &self.fields.heading;
                }
                if (target) |t| if (t.items.len == 0) {
                    self.field = t;
                    self.field_at = depth;
                    self.field_alloc = item;
                };
                return;
            }
            // The number and heading of a container.
            if (parent.kind == .plain and (is_num or is_heading) and depth > 2 and !eq(u8, parent.name, "meta")) {
                self.field = &parent.label;
                self.field_at = depth;
                self.field_alloc = self.keep.allocator();
                if (parent.label.items.len > 0) try parent.label.append(self.field_alloc, ' ');
            }
        }

        fn characters(self: *Self, t: []const u8) Error!void {
            if (self.field) |f| if (f.items.len < 1000) {
                // One space for any run of white space.
                for (t) |c| {
                    const white = c == ' ' or c == '\n' or c == '\r' or c == '\t';
                    if (white and (f.items.len == 0 or f.items[f.items.len - 1] == ' ')) continue;
                    try f.append(self.field_alloc, if (white) ' ' else c);
                }
            };
            const a = self.reading() orelse return;
            if (std.mem.trim(u8, t, " \t\r\n").len > 0) self.after_num = false;
            if (self.text.out.items.len <= self.max_text or self.law_at != 0) try self.text.add(a, t);
        }

        fn end(self: *Self) Error!void {
            const depth = self.frames.items.len;
            const frame = self.frames.items[depth - 1];
            if (self.field != null and self.field_at == depth) self.field = null;
            if (self.pending_title) |p| if (p.items.len > 0) {
                self.title_number = trim(p.items);
                self.pending_title = null;
            };
            if (self.pending_release) |p| if (self.field == null and p.items.len > 0) {
                self.release = trim(p.items);
                self.pending_release = null;
            };
            if (self.reading() != null and block_names.has(frame.name)) self.text.brk = true;
            if (std.mem.eql(u8, frame.name, "num") or std.mem.eql(u8, frame.name, "SECTNO")) {
                self.after_num = true;
                self.text.space = true;
            }
            if (frame.kind == .unit) {
                if (self.law_at != 0) {
                    const keep = self.keep.allocator();
                    const s = &self.sections.items[self.sections.items.len - 1];
                    s.end = self.text.out.items.len;
                    s.num = try keep.dupe(u8, trim(self.fields.num.items));
                    s.heading = try keep.dupe(u8, trim(self.fields.heading.items));
                } else try self.emitUnit();
                self.unit_at = 0;
            }
            if (frame.kind == .law) {
                try self.emitLaw();
                self.law_at = 0;
                self.text = .{};
            }
            if (frame.kind == .skip) self.skip_at = 0;
            _ = self.frames.pop();
        }

        /// The headings of the containers around what is being read, outermost first.
        fn crumbs(self: *Self, a: Allocator) Error![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (self.frames.items) |f| {
                const label = std.mem.trim(u8, f.label.items, " ");
                if (label.len == 0) continue;
                if (out.items.len > 0) try out.appendSlice(a, " > ");
                try out.appendSlice(a, label);
            }
            return out.items;
        }

        /// `id`, made different if this file has already given it.
        fn unique(self: *Self, a: Allocator, id: []const u8) Error![]const u8 {
            const keep = self.keep.allocator();
            const got = try self.seen.getOrPut(keep, id);
            if (!got.found_existing) {
                got.key_ptr.* = try keep.dupe(u8, id);
                got.value_ptr.* = 1;
                return id;
            }
            got.value_ptr.* += 1;
            return std.fmt.allocPrint(a, "{s}~{d}", .{ id, got.value_ptr.* });
        }

        fn add(a: Allocator, extra: *std.ArrayList(doc.Extra), key: []const u8, value: []const u8) Error!void {
            if (value.len > 0) try extra.append(a, .{ .key = key, .value = value });
        }

        fn emitUnit(self: *Self) Error!void {
            const a = self.item.allocator();
            const num = trim(self.fields.num.items);
            var heading = trim(self.fields.heading.items);
            const name = stem(self.file);
            var extra: std.ArrayList(doc.Extra) = .empty;
            var id: []const u8 = "";
            var title: []const u8 = "";
            var url: ?[]const u8 = null;
            var published: ?i64 = null;
            var dataset: []const u8 = "";
            try add(a, &extra, "jurisdiction", "United States");
            switch (self.schema) {
                .usc => {
                    dataset = "United States Code";
                    // `/us/usc/t42/s1983`
                    const t = digitsAfter(self.identifier, "/usc/t");
                    const at = std.mem.lastIndexOf(u8, self.identifier, "/s");
                    const section = if (std.mem.eql(u8, self.unit_type, "section") and at != null) self.identifier[at.? + 2 ..] else "";
                    var cite: []const u8 = "";
                    if (t.len > 0 and section.len > 0) {
                        cite = try std.fmt.allocPrint(a, "{s} U.S.C. § {s}", .{ t, section });
                        url = try std.fmt.allocPrint(a, "https://uscode.house.gov/view.xhtml?req=granuleid:USC-prelim-title{s}-section{s}&num=0&edition=prelim", .{ t, section });
                        title = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ cite, if (heading.len > 0) ". " else "", heading });
                        try add(a, &extra, "section", section);
                    } else {
                        title = try std.fmt.allocPrint(a, "{s}{s}{s} (U.S. Code {s})", .{ num, if (num.len > 0 and heading.len > 0) ". " else "", heading, name });
                    }
                    id = if (self.identifier.len > 0) try std.fmt.allocPrint(a, "usc:{s}", .{self.identifier}) else try std.fmt.allocPrint(a, "usc:{s}:{d}", .{ name, self.ordinal });
                    try add(a, &extra, "cite", cite);
                    try add(a, &extra, "title_number", t);
                    try add(a, &extra, "release", self.release);
                    try add(a, &extra, "status", "current");
                },
                .ecfr => {
                    dataset = "Electronic Code of Federal Regulations";
                    const t = self.title_number;
                    const n = trim(self.n_attr);
                    const is_section = std.mem.eql(u8, self.unit_type, "DIV8");
                    const bare = unmarked(n);
                    const cite = if (is_section) try std.fmt.allocPrint(a, "{s} CFR § {s}", .{ t, bare }) else try std.fmt.allocPrint(a, "{s} CFR {s}", .{ t, n });
                    // The heading repeats the number.
                    if (std.mem.startsWith(u8, heading, n)) heading = trim(heading[n.len..]);
                    title = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ cite, if (heading.len > 0) ". " else "", heading });
                    var part: []const u8 = "";
                    for (self.frames.items) |f| {
                        if (std.mem.eql(u8, f.name, "DIV5")) part = f.label.items;
                    }
                    if (is_section) {
                        id = try std.fmt.allocPrint(a, "ecfr:{s}:{s}", .{ t, bare });
                        url = try std.fmt.allocPrint(a, "https://www.ecfr.gov/current/title-{s}/section-{s}", .{ t, bare });
                        if (std.mem.indexOfAny(u8, bare, " /?#")) |_| url = null;
                    } else id = try std.fmt.allocPrint(a, "ecfr:{s}:{s}:{s}", .{ t, clip(part, 60), n });
                    try add(a, &extra, "cite", cite);
                    try add(a, &extra, "title_number", t);
                    try add(a, &extra, "section", if (is_section) bare else "");
                    try add(a, &extra, "amended", self.release);
                    try add(a, &extra, "status", "current");
                },
                .cfr => {
                    dataset = "Code of Federal Regulations";
                    const year = yearAfter(name, "CFR-") orelse "";
                    const t = digitsAfter(name, "-title");
                    const bare = unmarked(num);
                    var cite: []const u8 = "";
                    if (bare.len > 0) {
                        cite = try std.fmt.allocPrint(a, "{s} CFR § {s}", .{ t, bare });
                        id = try std.fmt.allocPrint(a, "cfr:{s}:{s}:{s}", .{ year, t, bare });
                    } else id = try std.fmt.allocPrint(a, "cfr:{s}:{d}", .{ name, self.ordinal });
                    title = try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}", .{ cite, if (cite.len > 0 and heading.len > 0) ". " else "", heading, if (year.len > 0) " (" else "", year, if (year.len > 0) " edition)" else "" });
                    published = cap.decisionTime(year);
                    try add(a, &extra, "cite", cite);
                    try add(a, &extra, "title_number", t);
                    try add(a, &extra, "section", bare);
                    try add(a, &extra, "year", year);
                    try add(a, &extra, "status", "historical");
                },
                .fedreg => {
                    dataset = "Federal Register";
                    const date = if (yearAfter(name, "FR-") != null and name.len >= 13) name[3..13] else "";
                    const number = try documentNumber(a, self.fields.frdoc.items);
                    const agency = trim(self.fields.agency.items);
                    if (number.len > 0) {
                        id = try std.fmt.allocPrint(a, "fr:{s}", .{number});
                        url = try std.fmt.allocPrint(a, "https://www.federalregister.gov/d/{s}", .{number});
                    } else id = try std.fmt.allocPrint(a, "fr:{s}:{d}", .{ name, self.ordinal });
                    const kinds = [_]struct { []const u8, []const u8 }{ .{ "RULE", "Rule" }, .{ "PRORULE", "Proposed rule" }, .{ "NOTICE", "Notice" }, .{ "PRESDOCU", "Presidential document" } };
                    var what: []const u8 = "";
                    for (kinds) |k| {
                        if (std.mem.eql(u8, k[0], self.unit_type)) what = k[1];
                    }
                    title = try std.fmt.allocPrint(a, "{s} (Federal Register {s})", .{ if (heading.len > 0) heading else what, date });
                    published = cap.decisionTime(date);
                    try add(a, &extra, "agency", agency);
                    try add(a, &extra, "document_type", what);
                    try add(a, &extra, "document_number", number);
                },
                .uslm => unreachable,
            }
            var cited: citations.Found = .{ .arena = a };
            for (self.refs.items) |r| try cited.add(r.cite);
            try cited.scan(self.text.out.items);
            try cited.appendTo(&extra);
            var text: std.ArrayList(u8) = .empty;
            const path = try self.crumbs(a);
            try text.print(a, "{s}\n\n{s}{s}{s}", .{ title, path, if (path.len > 0) "\n\n" else "", self.text.out.items });
            try self.send(a, id, title, url, published, dataset, extra.items, text.items, self.text.out.items.len);
        }

        fn emitLaw(self: *Self) Error!void {
            self.laws += 1;
            const f = &self.law_fields;
            const name = stem(self.file);
            const short = trim(f.heading.items);
            const cite = trim(f.cite.items);
            const date = trim(f.date.items);
            const law = if (short.len > 0) short else if (cite.len > 0) cite else name;
            const n: usize = @max(self.sections.items.len, 1);
            for (0..n) |i| {
                _ = self.item.reset(.retain_capacity);
                const a = self.item.allocator();
                const s: ?Section = if (self.sections.items.len > 0) self.sections.items[i] else null;
                // With several sections, what comes before the first (the long title) goes with it.
                const from: usize = if (s) |x| (if (i == 0) 0 else x.start) else 0;
                const to: usize = if (s) |x| (if (i + 1 == n) self.text.out.items.len else x.end) else self.text.out.items.len;
                const body = std.mem.trim(u8, self.text.out.items[from..to], " \n");
                var title: []const u8 = law;
                if (s) |x| if (x.num.len > 0 and n > 1) {
                    title = try std.fmt.allocPrint(a, "{s}, {s}{s}{s}", .{ law, x.num, if (x.heading.len > 0) ". " else "", x.heading });
                };
                if (cite.len > 0 and !std.mem.eql(u8, title, cite)) title = try std.fmt.allocPrint(a, "{s} ({s})", .{ title, cite });
                var extra: std.ArrayList(doc.Extra) = .empty;
                try add(a, &extra, "jurisdiction", "United States");
                try add(a, &extra, "cite", cite);
                try add(a, &extra, "law", short);
                try add(a, &extra, "section", if (s) |x| std.mem.trimStart(u8, x.num, "SECTIONsection. ") else "");
                var cited: citations.Found = .{ .arena = a };
                const last = i + 1 == n;
                for (self.refs.items) |r| if (r.at >= from and (r.at < to or last)) try cited.add(r.cite);
                try cited.scan(body);
                try cited.appendTo(&extra);
                var text: std.ArrayList(u8) = .empty;
                const path = if (s) |x| x.crumbs else "";
                try text.print(a, "{s}\n\n{s}{s}{s}", .{ title, path, if (path.len > 0) "\n\n" else "", body });
                const id = try std.fmt.allocPrint(a, "law:{s}:{d}:{d}", .{ name, self.laws, i + 1 });
                const dataset: []const u8 = if (std.mem.startsWith(u8, name, "COMPS")) "Statute Compilations" else if (std.mem.startsWith(u8, name, "STATUTE")) "United States Statutes at Large" else "Public and Private Laws";
                try self.send(a, id, title, null, cap.decisionTime(date), dataset, extra.items, text.items, body.len);
            }
        }

        fn send(self: *Self, a: Allocator, raw_id: []const u8, title: []const u8, url: ?[]const u8, published: ?i64, dataset: []const u8, extra: []const doc.Extra, text: []const u8, body_len: usize) Error!void {
            // A heading alone (a reserved section) is nothing to find.
            if (body_len == 0) return;
            const id = try self.unique(a, raw_id);
            if (text.len > self.max_text) return self.sink.tooLarge(id);
            var all: std.ArrayList(doc.Extra) = .empty;
            // Every section is on one of a few official sites (see 0084).
            try all.append(a, .{ .key = "domain_limit", .value = "none" });
            try all.appendSlice(a, extra);
            self.documents += 1;
            switch (self.sink.document(.{
                .connector = "",
                .source_id = id,
                .source_dataset = dataset,
                .canonical_url = url,
                .title = title,
                .text = text,
                .content_type = "text/plain",
                .published_at = published,
                .extra = all.items,
            })) {
                .ok => {},
                .stopped => return error.Stopped,
                .out_of_memory => return error.OutOfMemory,
            }
        }
    };
}

const testing = std.testing;

const Collect = struct {
    arena: *std.heap.ArenaAllocator,
    docs: *std.ArrayList(doc.Document),

    pub fn document(self: Collect, d: doc.Document) Step {
        const a = self.arena.allocator();
        var extra = a.alloc(doc.Extra, d.extra.len) catch return .out_of_memory;
        for (d.extra, 0..) |e, i| extra[i] = .{ .key = a.dupe(u8, e.key) catch return .out_of_memory, .value = a.dupe(u8, e.value) catch return .out_of_memory };
        var c = d;
        c.source_id = a.dupe(u8, d.source_id) catch return .out_of_memory;
        c.title = a.dupe(u8, d.title.?) catch return .out_of_memory;
        c.text = a.dupe(u8, d.text.?) catch return .out_of_memory;
        c.canonical_url = if (d.canonical_url) |u| a.dupe(u8, u) catch return .out_of_memory else null;
        c.extra = extra;
        self.docs.append(a, c) catch return .out_of_memory;
        return .ok;
    }

    pub fn tooLarge(_: Collect, _: []const u8) void {}
};

fn readAll(arena: *std.heap.ArenaAllocator, file: []const u8, xml: []const u8) ![]const doc.Document {
    var docs: std.ArrayList(doc.Document) = .empty;
    _ = try Reader(Collect).run(testing.allocator, .{ .arena = arena, .docs = &docs }, file, xml, 1 << 20);
    return docs.items;
}

fn extraOf(d: doc.Document, key: []const u8) []const u8 {
    for (d.extra) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
    return "";
}

test "a section records what it cites, from marked references and from its words" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const docs = try readAll(&arena, "usc01.xml",
        \\<uscDoc><main><section identifier="/us/usc/t1/s2"><num>§ 2.</num><heading>Lamps</heading>
        \\<content>See <ref href="/us/usc/t42/s1983">section 1983 of title 42</ref>, 40 CFR 60.1 and <ref href="/us/usc/t1/s2">this section</ref>.</content></section></main></uscDoc>
    );
    var got: std.ArrayList(u8) = .empty;
    for (docs[0].extra) |e| if (std.mem.eql(u8, e.key, "cites")) try got.print(arena.allocator(), "{s};", .{e.value});
    try testing.expectEqualStrings("42 U.S.C. § 1983;40 CFR § 60.1;", got.items);
}

test "a section of the United States Code, with its path, and quoted sections left inside it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const docs = try readAll(&arena, "usc01.xml",
        \\<uscDoc><meta><docPublicationName>Online@1-1</docPublicationName></meta><main>
        \\<title><num>Title 1—</num><heading>GENERAL PROVISIONS</heading><toc><tocItem>ignored</tocItem></toc>
        \\<section identifier="/us/usc/t1/s2"><num value="2">§ 2.</num><heading> Lanterns</heading><content><p>A lantern is a lamp.</p></content>
        \\<notes><note><quotedContent><section><num>1.</num><content>Quoted words.</content></section></quotedContent></note></notes></section>
        \\<section identifier="/us/usc/t1/s2"><num value="2">§ 2.</num><heading>Again</heading><content>Second.</content></section>
        \\</title></main></uscDoc>
    );
    try testing.expectEqual(@as(usize, 2), docs.len);
    try testing.expectEqualStrings("usc:/us/usc/t1/s2", docs[0].source_id);
    try testing.expectEqualStrings("usc:/us/usc/t1/s2~2", docs[1].source_id);
    try testing.expectEqualStrings("1 U.S.C. § 2. Lanterns", docs[0].title.?);
    try testing.expect(std.mem.indexOf(u8, docs[0].text.?, "Title 1— GENERAL PROVISIONS\n\n§ 2. Lanterns\n\nA lantern is a lamp.") != null);
    try testing.expect(std.mem.indexOf(u8, docs[0].text.?, "Quoted words.") != null);
    try testing.expect(std.mem.indexOf(u8, docs[0].text.?, "ignored") == null);
    try testing.expectEqualStrings("Online@1-1", extraOf(docs[0], "release"));
    try testing.expect(docs[0].published_at == null);
}

test "sections of the electronic and annual Code of Federal Regulations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const e = try readAll(&arena, "ECFR-title1.xml",
        \\<DLPSTEXTCLASS><HEADER><IDNO TYPE="title">
        \\1</IDNO></HEADER><TEXT><BODY><ECFRBRWS><AMDDATE>Dec. 29, 2022
        \\</AMDDATE><DIV5 N="2" TYPE="PART"><HEAD>PART 2—GENERAL</HEAD>
        \\<DIV8 N="§ 2.1" TYPE="SECTION"><HEAD>§ 2.1   Scope.</HEAD><P>(a) Words.</P></DIV8></DIV5></ECFRBRWS></BODY></TEXT></DLPSTEXTCLASS>
    );
    try testing.expectEqual(@as(usize, 1), e.len);
    try testing.expectEqualStrings("ecfr:1:2.1", e[0].source_id);
    try testing.expectEqualStrings("1 CFR § 2.1. Scope", e[0].title.?);
    try testing.expectEqualStrings("https://www.ecfr.gov/current/title-1/section-2.1", e[0].canonical_url.?);
    try testing.expectEqualStrings("Dec. 29, 2022", extraOf(e[0], "amended"));
    try testing.expect(std.mem.indexOf(u8, e[0].text.?, "PART 2—GENERAL") != null);

    const c = try readAll(&arena, "CFR-2011-title8-vol1.xml",
        \\<CFRDOC><TITLE><PART><HD SOURCE="HED">PART 100—STATEMENT</HD><CONTENTS><SECTNO>100.1</SECTNO></CONTENTS>
        \\<SECTION><SECTNO>§ 100.1</SECTNO><SUBJECT>Introduction.</SUBJECT><P>Delegated.</P></SECTION>
        \\<SECTION><SECTNO>§ 100.2</SECTNO></SECTION></PART></TITLE></CFRDOC>
    );
    try testing.expectEqualStrings("cfr:2011:8:100.1", c[0].source_id);
    try testing.expectEqualStrings("8 CFR § 100.1. Introduction (2011 edition)", c[0].title.?);
    try testing.expectEqualStrings("historical", extraOf(c[0], "status"));
    try testing.expectEqual(cap.decisionTime("2011").?, c[0].published_at.?);
}

test "rules and notices of the Federal Register" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const docs = try readAll(&arena, "FR-2013-01-03.xml",
        \\<FEDREG><RULES><RULE><PREAMB><AGENCY TYPE="F">DEPARTMENT OF LAMPS</AGENCY><SUBJECT>Lamp Oil</SUBJECT></PREAMB>
        \\<SUPLINF><P>Body.</P></SUPLINF><FRDOC>[FR Doc. 2012–31500 Filed 1–2–13; 8:45 am]</FRDOC></RULE></RULES></FEDREG>
    );
    try testing.expectEqual(@as(usize, 1), docs.len);
    try testing.expectEqualStrings("fr:2012-31500", docs[0].source_id);
    try testing.expectEqualStrings("Lamp Oil (Federal Register 2013-01-03)", docs[0].title.?);
    try testing.expectEqualStrings("DEPARTMENT OF LAMPS", extraOf(docs[0], "agency"));
    try testing.expectEqual(cap.decisionTime("2013-01-03").?, docs[0].published_at.?);
}

test "a law gives a document per section, or one if it has none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const docs = try readAll(&arena, "STATUTE-43.xml",
        \\<statutesAtLarge><meta><dc:title>ignored</dc:title></meta><main><collection><component>
        \\<pLaw><meta><dc:title>Lamp Act</dc:title><citableAs>43 Stat. 1</citableAs><dc:date>1924-01-25</dc:date></meta><main>
        \\<longTitle><officialTitle>An Act about lamps.</officialTitle></longTitle>
        \\<section><content>Lamps shall be lit.</content></section>
        \\<section><num>Sec. 2.</num><sidenote>Margin.</sidenote><content>Oil is free.</content></section></main></pLaw>
        \\</component><component><resolution><meta><citableAs>43 Stat. 2</citableAs></meta><main><content>Resolved, to adjourn.</content></main></resolution></component>
        \\</collection></main></statutesAtLarge>
    );
    try testing.expectEqual(@as(usize, 3), docs.len);
    try testing.expectEqualStrings("Lamp Act (43 Stat. 1)", docs[0].title.?);
    try testing.expectEqualStrings("Lamp Act, Sec. 2 (43 Stat. 1)", docs[1].title.?);
    try testing.expect(std.mem.indexOf(u8, docs[0].text.?, "An Act about lamps.\n\nLamps shall be lit.") != null);
    try testing.expect(std.mem.indexOf(u8, docs[1].text.?, "Margin") == null);
    try testing.expectEqualStrings("law:STATUTE-43:1:2", docs[1].source_id);
    try testing.expectEqual(cap.decisionTime("1924-01-25").?, docs[0].published_at.?);
    try testing.expectEqualStrings("43 Stat. 2", docs[2].title.?);
}

test "a file that is not one of the schemas, or is broken, is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.UnknownSchema, readAll(&arena, "x.xml", "<html/>"));
    try testing.expectError(error.Malformed, readAll(&arena, "x.xml", "<uscDoc><section>"));
}

test "a section of the Michigan Compiled Laws, current and archived" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var docs: std.ArrayList(doc.Document) = .empty;
    const xml =
        \\<MCLChapterInfo><Name>750</Name><Title>PENAL CODE</Title><MCLDocumentInfoCollection>
        \\<MCLStatuteInfo><Name>Act 328 of 1931</Name><Heading>PENAL CODE</Heading><MCLDocumentInfoCollection>
        \\<MCLSectionInfo><Repealed>false</Repealed><History><HistoryInfo><Type>PA</Type></HistoryInfo></History>
        \\<MCLNumber>750.3</MCLNumber><CatchLine>Lamps.</CatchLine>
        \\<EditorsNotes><EditorsNoteInfo><Type>Constitutionality</Type><Text>&lt;P&gt;Upheld in Lamp v Wick, 1 Mich 1.&lt;/P&gt;</Text></EditorsNoteInfo></EditorsNotes>
        \\<HistoryText>&lt;HistoryData&gt;1931, Act 328&lt;/HistoryData&gt;</HistoryText>
        \\<BodyText>&lt;Section-Number&gt;Sec. 3.&lt;/Section-Number&gt;&lt;Paragraph&gt;&lt;P&gt;A lamp &amp;amp; a wick.&lt;/P&gt;&lt;/Paragraph&gt;</BodyText></MCLSectionInfo>
        \\<MCLSectionInfo><Repealed>true</Repealed><MCLNumber>750.4</MCLNumber><CatchLine>Repealed. 1995.</CatchLine><BodyText></BodyText></MCLSectionInfo>
        \\</MCLDocumentInfoCollection></MCLStatuteInfo></MCLDocumentInfoCollection></MCLChapterInfo>
    ;
    const sink: Collect = .{ .arena = &arena, .docs = &docs };
    try testing.expectError(error.Michigan, Reader(Collect).run(testing.allocator, sink, "Chapter 750.xml", xml, 1 << 20));
    try testing.expectEqual(@as(u32, 2), try mcl.run(testing.allocator, sink, xml, null, 1 << 20));
    try testing.expectEqualStrings("mcl:750.3", docs.items[0].source_id);
    try testing.expectEqualStrings("MCL 750.3. Lamps", docs.items[0].title.?);
    const text = docs.items[0].text.?;
    try testing.expect(std.mem.indexOf(u8, text, "Chapter 750 PENAL CODE > Act 328 of 1931: PENAL CODE") != null);
    try testing.expect(std.mem.indexOf(u8, text, "A lamp & a wick.") != null);
    try testing.expect(std.mem.indexOf(u8, text, "History: 1931, Act 328") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Notes: Upheld in Lamp v Wick, 1 Mich 1.") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Constitutionality") == null);
    try testing.expectEqualStrings("https://www.legislature.mi.gov/Laws/MCL?objectName=mcl-750-3", docs.items[0].canonical_url.?);
    try testing.expectEqualStrings("repealed", extraOf(docs.items[1], "status"));

    var constitution: std.ArrayList(doc.Document) = .empty;
    _ = try mcl.run(testing.allocator, Collect{ .arena = &arena, .docs = &constitution }, "<MCLChapterInfo><MCLSectionInfo><MCLNumber>Article I § 1</MCLNumber><CatchLine>Political power.</CatchLine></MCLSectionInfo></MCLChapterInfo>", null, 1 << 20);
    try testing.expectEqualStrings("Const 1963, Article I § 1. Political power", constitution.items[0].title.?);

    const date = mcl.snapshotOf("a/2007-10-02/mcl-xml-2007-10-02.zip").?;
    try testing.expect(mcl.snapshotOf("statutes/Chapter 750.xml") == null);
    _ = try mcl.run(testing.allocator, sink, xml, date, 1 << 20);
    try testing.expectEqualStrings("mcl:2007-10-02:750.3", docs.items[2].source_id);
    try testing.expectEqualStrings("historical", extraOf(docs.items[2], "status"));
}

test "headings ending in quotation marks and dashes stay whole characters" {
    try testing.expectEqualStrings("The word “vessel”", trim(" The word “vessel”.—"));
    try testing.expectEqualStrings("‘a’", trim("—‘a’ –"));
    try testing.expectEqualStrings("2.1", unmarked("§§ 2.1"));
    try testing.expectEqualStrings("a", clip("a—b", 3));
}
