//! The Michigan Compiled Laws, from the Legislature's XML, one `MCLChapterInfo` file per chapter
//! (docs/decisions/0085). A section is a document; its text is markup escaped inside `BodyText`. Pure: it reads
//! bytes and calls the sink, no I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const xmlzig = @import("xmlzig");
const doc = @import("../../document.zig");
const citations = @import("../../citations.zig");
const htmltext = @import("../../htmltext.zig");

pub const Error = error{ OutOfMemory, Stopped, Malformed };

/// The fields of a chapter, act, division or section that are read, by element name.
const Field = enum { Name, Title, Heading, ShortTitle, DivisionType, DivisionNumber, DivisionTitle, MCLNumber, CatchLine, BodyText, HistoryText, Repealed, Notes };

const Level = struct {
    fields: std.EnumArray(Field, std.ArrayList(u8)) = .initFill(.empty),
    arena: std.heap.ArenaAllocator,

    fn get(self: *const Level, f: Field) []const u8 {
        return std.mem.trim(u8, self.fields.getPtrConst(f).items, " \t\r\n");
    }
};

fn isLevel(name: []const u8) bool {
    for ([_][]const u8{ "MCLChapterInfo", "MCLStatuteInfo", "MCLDivisionInfo", "MCLSectionInfo" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// The date of an archived copy, from a name such as `mcl-xml-2007-10-02.zip`, or null for current law.
pub fn snapshotOf(path: []const u8) ?[]const u8 {
    const name = std.fs.path.basename(path);
    var i: usize = 0;
    while (i + 10 <= name.len) : (i += 1) {
        const d = name[i..][0..10];
        const shape = for (d, 0..) |c, k| {
            if (if (k == 4 or k == 7) c != '-' else !std.ascii.isDigit(c)) break false;
        } else true;
        if (shape) return d;
    }
    return null;
}

/// The text of markup such as `<Section-Number>Sec. 3.</Section-Number><Paragraph><P>…</P></Paragraph>`.
fn plain(a: Allocator, markup: []const u8) Allocator.Error![]const u8 {
    if (markup.len == 0) return "";
    return std.mem.trim(u8, try htmltext.toText(a, markup), " \t\r\n");
}

/// Reads one chapter file. `sink.document(d)` gets each section, `sink.tooLarge(id)` each one over `max_text`.
/// `snapshot` is the date of an archived copy: its sections are documents of their own.
pub fn run(gpa: Allocator, sink: anytype, bytes: []const u8, snapshot: ?[]const u8, max_text: usize) Error!u32 {
    var src: Io.Reader = .fixed(bytes);
    var rd = xmlzig.Reader.init(gpa, &src, .{ .namespaces = false, .doctype = .reject, .max_token_bytes = 64 * 1024 * 1024 }, null);
    defer rd.deinit();

    // One level for each chapter, act, division and section now open, with the depth of its element.
    var levels: std.ArrayList(struct { level: *Level, depth: usize }) = .empty;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer {
        for (levels.items) |l| l.level.arena.deinit();
        arena.deinit();
    }
    var depth: usize = 0;
    var field: ?Field = null;
    var documents: u32 = 0;
    // Inside the editor's notes or commentary of a level, whose `Text` elements lie two further down.
    var in_notes = false;
    while (true) {
        const ev = rd.next() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Malformed;
        switch (ev) {
            .start_element => |s| {
                depth += 1;
                const name = s.name.qualified;
                if (isLevel(name)) {
                    const level = try arena.allocator().create(Level);
                    level.* = .{ .arena = .init(gpa) };
                    errdefer level.arena.deinit();
                    try levels.append(arena.allocator(), .{ .level = level, .depth = depth });
                } else if (levels.items.len > 0 and depth == levels.items[levels.items.len - 1].depth + 1) {
                    field = std.meta.stringToEnum(Field, name);
                    in_notes = std.mem.eql(u8, name, "EditorsNotes") or std.mem.eql(u8, name, "Commentary");
                } else if (in_notes and std.mem.eql(u8, name, "Text") and depth == levels.items[levels.items.len - 1].depth + 3) {
                    field = .Notes;
                    const level = levels.items[levels.items.len - 1].level;
                    if (level.fields.getPtr(.Notes).items.len > 0) try level.fields.getPtr(.Notes).appendSlice(level.arena.allocator(), "\n");
                }
            },
            .text, .cdata => |t| if (field) |f| {
                const level = levels.items[levels.items.len - 1].level;
                if (level.fields.getPtr(f).items.len <= max_text) try level.fields.getPtr(f).appendSlice(level.arena.allocator(), t);
            },
            .end_element => |e| {
                if (levels.items.len > 0) {
                    const top = levels.items[levels.items.len - 1];
                    if (depth == top.depth + 1 or (field == .Notes and depth == top.depth + 3)) field = null;
                    if (depth == top.depth + 1) in_notes = false;
                    if (depth == top.depth) {
                        if (std.mem.eql(u8, e.name.qualified, "MCLSectionInfo")) {
                            var outer: [8]*const Level = undefined;
                            const n = @min(levels.items.len - 1, outer.len);
                            for (levels.items[0..n], outer[0..n]) |l, *o| o.* = l.level;
                            if (try emit(top.level, outer[0..n], sink, snapshot, max_text)) documents += 1;
                        }
                        top.level.arena.deinit();
                        _ = levels.pop();
                    }
                }
                depth -= 1;
            },
            .end_of_document => return documents,
            else => {},
        }
    }
}

fn emit(section: *Level, outer: []const *const Level, sink: anytype, snapshot: ?[]const u8, max_text: usize) Error!bool {
    const a = section.arena.allocator();
    const number = section.get(.MCLNumber);
    if (number.len == 0) return false;
    const catch_line = try plain(a, section.get(.CatchLine));
    const body = try plain(a, section.get(.BodyText));
    const history = try plain(a, section.get(.HistoryText));
    const notes = try plain(a, section.get(.Notes));
    const repealed = std.mem.eql(u8, section.get(.Repealed), "true");
    if (body.len == 0 and catch_line.len == 0) return false;

    // The first chapter file is the state constitution, whose sections are numbered `Article I § 1`.
    const constitution = std.mem.startsWith(u8, number, "Article ") or std.mem.startsWith(u8, number, "Schedule ");
    const cite = try std.fmt.allocPrint(a, "{s} {s}", .{ if (constitution) "Const 1963," else "MCL", number });
    const short = std.mem.trimEnd(u8, catch_line, ".");
    const title = if (snapshot) |d|
        try std.fmt.allocPrint(a, "{s}{s}{s} (as of {s})", .{ cite, if (short.len > 0) ". " else "", short, d })
    else
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ cite, if (short.len > 0) ". " else "", short });

    // Where the section stands: the chapter, the act and the divisions around it.
    var path: std.ArrayList(u8) = .empty;
    var act: []const u8 = "";
    for (outer) |l| {
        const name = l.get(.Name);
        const kind = l.get(.DivisionType);
        var label: []const u8 = "";
        if (kind.len > 0) {
            label = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ kind, l.get(.DivisionNumber), l.get(.DivisionTitle) });
        } else if (l.get(.Heading).len > 0 or l.get(.ShortTitle).len > 0) {
            act = name;
            label = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, if (l.get(.ShortTitle).len > 0) l.get(.ShortTitle) else l.get(.Heading) });
        } else if (name.len > 0) {
            label = try std.fmt.allocPrint(a, "Chapter {s} {s}", .{ name, l.get(.Title) });
        }
        if (label.len == 0) continue;
        if (path.items.len > 0) try path.appendSlice(a, " > ");
        try path.appendSlice(a, label);
    }

    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s}\n\n", .{title});
    if (path.items.len > 0) try text.print(a, "{s}\n\n", .{path.items});
    if (body.len > 0) try text.print(a, "{s}\n\n", .{body});
    if (history.len > 0) try text.print(a, "History: {s}\n\n", .{history});
    if (notes.len > 0) try text.print(a, "Notes: {s}", .{notes});

    const id = if (snapshot) |d| try std.fmt.allocPrint(a, "mcl:{s}:{s}", .{ d, number }) else try std.fmt.allocPrint(a, "mcl:{s}", .{number});
    if (text.items.len > max_text) {
        sink.tooLarge(id);
        return false;
    }
    // The Legislature's address of a section: `mcl-750-3`. Numbers with other marks in them have none here.
    var url: ?[]const u8 = null;
    if (snapshot == null) {
        const slug = try a.dupe(u8, number);
        const simple = for (slug) |*c| {
            if (c.* == '.') c.* = '-' else if (!std.ascii.isAlphanumeric(c.*)) break false;
        } else true;
        if (simple) url = try std.fmt.allocPrint(a, "https://www.legislature.mi.gov/Laws/MCL?objectName=mcl-{s}", .{slug});
    }
    var extra: std.ArrayList(doc.Extra) = .empty;
    const fields = [_]doc.Extra{
        .{ .key = "domain_limit", .value = "none" },
        .{ .key = "jurisdiction", .value = "Michigan" },
        .{ .key = "cite", .value = cite },
        .{ .key = "section", .value = number },
        .{ .key = "law", .value = act },
        .{ .key = "status", .value = if (snapshot != null) "historical" else if (repealed) "repealed" else "current" },
        .{ .key = "snapshot", .value = snapshot orelse "" },
    };
    for (fields) |f| if (f.value.len > 0) try extra.append(a, f);
    var cited: citations.Found = .{ .arena = a };
    try cited.scan(body);
    try cited.scan(notes);
    try cited.appendTo(&extra);
    switch (sink.document(.{
        .connector = "",
        .source_id = id,
        .source_dataset = "Michigan Compiled Laws",
        .canonical_url = url,
        .title = title,
        .text = std.mem.trimEnd(u8, text.items, "\n"),
        .content_type = "text/plain",
        .extra = extra.items,
    })) {
        .ok => return true,
        .stopped => return error.Stopped,
        .out_of_memory => return error.OutOfMemory,
    }
}
