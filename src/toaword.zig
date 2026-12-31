//! A Table of Authorities inside a Word file (docs/decisions/0141): a citation mark (a `TA` field) where each authority
//! is cited, and Word's own table (`TOA` fields) with the entries already written out, so that LibreOffice and OnlyOffice
//! show it and Word can make it again. What this wrote before is taken out first, so a file can be given again and again.
//!
//! The file is rewritten as text, not re-serialised: everything not added or replaced stays byte for byte.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const toa = @import("toa.zig");
const ziparchive = @import("ziparchive.zig");

pub const Error = error{ OutOfMemory, Io, NotWord, TooLarge };

/// The most a Word file may unpack to.
const max_unpacked = 96 * 1024 * 1024;

/// The mark on the bookmark around each citation mark.
const mark_prefix = "_dkTA_";
/// Bookmark numbers of the marks start here, clear of a document's own.
const mark_ids = 900_000;
/// Where a person wants the table.
pub const placeholder = "[[TOA]]";

pub const Made = struct { rows: []const toa.Row, file: []const u8, entries: usize, marks: usize };

/// `data` (a .docx) with its citation marks and table. `paged` are the entries with their page numbers, read from a PDF
/// of the same draft (`toa.table`); an entry cited in the file but not found in the PDF has no page. `dir` holds the
/// file while it is read.
pub fn apply(arena: Allocator, io: Io, dir: []const u8, style: toa.Style, data: []const u8, chosen: Chosen) Error!Made {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return error.Io;
    var fresh: [8]u8 = undefined;
    io.randomSecure(&fresh) catch return error.Io;
    const path = try std.fmt.allocPrint(arena, "{s}/draft-{s}.tmp", .{ dir, &std.fmt.bytesToHex(fresh, .lower) });
    {
        const f = cwd.createFile(io, path, .{ .exclusive = true, .permissions = Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
        defer f.close(io);
        f.writePositionalAll(io, data, 0) catch return error.Io;
    }
    defer cwd.deleteFile(io, path) catch {};
    const file = cwd.openFile(io, path, .{}) catch return error.Io;
    defer file.close(io);
    const archive = try arena.create(ziparchive.Archive);
    archive.open(arena, io, file) catch |e| return zipError(e);
    if (!archive.has("word/document.xml")) return error.NotWord;
    archive.budget = max_unpacked;
    const parts = try arena.alloc([2][]const u8, archive.entries.len);
    var body: ?usize = null;
    var notes: ?usize = null;
    var ends: ?usize = null;
    for (archive.entries, parts, 0..) |entry, *part, n| {
        part.* = .{ entry.name, archive.readEntry(arena, entry, max_unpacked) catch |e| return zipError(e) };
        if (std.mem.eql(u8, entry.name, "word/document.xml")) body = n;
        if (std.mem.eql(u8, entry.name, "word/footnotes.xml")) notes = n;
        if (std.mem.eql(u8, entry.name, "word/endnotes.xml")) ends = n;
    }
    const made = try rewrite(arena, style, parts[body.?][1], if (notes) |n| parts[n][1] else "", if (ends) |n| parts[n][1] else "", chosen);
    parts[body.?][1] = made.document;
    if (notes) |n| parts[n][1] = made.footnotes;
    if (ends) |n| parts[n][1] = made.endnotes;
    return .{ .file = try ziparchive.storedZip(arena, parts), .entries = made.entries, .marks = made.marks, .rows = made.rows };
}

fn zipError(e: ziparchive.Error) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        error.TooLarge => error.TooLarge,
        else => error.NotWord,
    };
}

/// What the person decided about one row shown for review.
pub const Edit = struct {
    /// The row as it was found.
    found: []const u8,
    text: []const u8,
    section: usize,
    pages: []const u8,
    keep: bool,
};

pub const Chosen = struct {
    /// What a PDF of the draft holds, with its pages.
    paged: []const toa.Entry = &.{},
    /// After review: one for each row shown; `paged` is then not needed.
    edits: []const Edit = &.{},
    /// Rows the person wrote in. Where the draft says one word for word, it is marked.
    added: []const toa.Row = &.{},
};

const Rewritten = struct { document: []const u8, footnotes: []const u8, endnotes: []const u8, entries: usize, marks: usize, rows: []const toa.Row };

pub fn rewrite(arena: Allocator, style: toa.Style, document: []const u8, footnotes: []const u8, endnotes: []const u8, chosen: Chosen) Error!Rewritten {
    var doc = try withoutBookmarks(arena, document);
    var notes = try withoutBookmarks(arena, footnotes);
    var ends = try withoutBookmarks(arena, endnotes);
    var at = try withoutTable(arena, style, &doc);
    if (at == null) at = try withoutPlaceholder(arena, &doc);
    // A page break after the table, when it is put at the head of a document that had no place for it.
    var own_break = false;
    if (at == null) {
        const body = std.mem.find(u8, doc, "<w:body>") orelse return error.NotWord;
        at = body + "<w:body>".len;
        own_break = true;
    }
    // Where the table goes, kept in step as old marks before it are taken out.
    const head = try withoutOldMarks(arena, style, doc[0..at.?], doc);
    doc = try std.mem.concat(arena, u8, &.{ head, try withoutOldMarks(arena, style, doc[at.?..], doc) });
    at = head.len;
    notes = try withoutOldMarks(arena, style, notes, notes);
    ends = try withoutOldMarks(arena, style, ends, ends);

    // The words of the body, then of the footnotes and endnotes, searched as one, so that a short form finds its full citation.
    var words: Words = .{ .arena = arena };
    try words.read(doc);
    const body_end = words.text.items.len;
    try words.read(notes);
    const notes_end = words.text.items.len;
    try words.read(ends);
    const found = try toa.gather(arena, style, words.text.items);

    var marks: [3]std.ArrayList(Insert) = .{ .empty, .empty, .empty };
    var named = try arena.alloc(bool, found.entries.len);
    @memset(named, false);
    var number: usize = 0;
    for (found.occurrences) |o| {
        const part: usize = if (o.at < body_end) 0 else if (o.at < notes_end) 1 else 2;
        const run = words.runAt(o.at) orelse continue;
        var entry = found.entries[o.entry];
        if (editOf(chosen.edits, entry.text)) |e| {
            if (!e.keep) continue;
            entry.text = e.text;
            entry.section = @min(e.section, style.sections.len - 1);
        }
        try marks[part].append(arena, .{ .at = run.end, .text = try markXml(arena, entry, !named[o.entry], number) });
        named[o.entry] = true;
        number += 1;
    }
    for (chosen.added) |row| {
        const entry: toa.Entry = .{ .section = row.section, .text = row.text, .pages = &.{} };
        var from: usize = 0;
        var long = true;
        while (std.mem.findPos(u8, words.text.items, from, row.text)) |here| {
            from = here + row.text.len;
            const run = words.runAt(here) orelse continue;
            const part: usize = if (here < body_end) 0 else if (here < notes_end) 1 else 2;
            try marks[part].append(arena, .{ .at = run.end, .text = try markXml(arena, entry, long, number) });
            long = false;
            number += 1;
        }
    }

    var rows: std.ArrayList(toa.Row) = .empty;
    if (chosen.edits.len > 0) {
        for (chosen.edits) |e| if (e.keep) try rows.append(arena, .{ .section = @min(e.section, style.sections.len - 1), .text = e.text, .pages = e.pages });
    } else {
        // What the PDF has, and after it what only the file has.
        for (chosen.paged) |p| try rows.append(arena, .{ .section = p.section, .text = p.text, .pages = try toa.pageList(arena, style, p.pages) });
        for (found.entries) |e| {
            for (chosen.paged) |p| {
                if (std.mem.eql(u8, p.text, e.text)) break;
            } else try rows.append(arena, .{ .section = e.section, .text = e.text, .pages = "" });
        }
    }
    try rows.appendSlice(arena, chosen.added);
    std.mem.sort(toa.Row, rows.items, {}, lessRow);

    try marks[0].append(arena, .{ .at = at.?, .text = try tableXml(arena, style, rows.items, own_break) });
    return .{ .document = try inserted(arena, doc, marks[0].items), .footnotes = try inserted(arena, notes, marks[1].items), .endnotes = try inserted(arena, ends, marks[2].items), .entries = rows.items.len, .marks = number, .rows = rows.items };
}

fn editOf(edits: []const Edit, found: []const u8) ?Edit {
    for (edits) |e| if (std.mem.eql(u8, e.found, found)) return e;
    return null;
}

fn lessRow(_: void, a: toa.Row, b: toa.Row) bool {
    if (a.section != b.section) return a.section < b.section;
    return std.ascii.orderIgnoreCase(a.text, b.text) == .lt;
}

// ---------------------------------------------------------------- reading

/// The next tag named `name` (`w:t`, not `w:tab`) at or after `from`.
fn tagAt(xml: []const u8, from: usize, name: []const u8) ?usize {
    var i = from;
    while (std.mem.findScalarPos(u8, xml, i, '<')) |lt| {
        const rest = xml[lt + 1 ..];
        if (rest.len > name.len and std.mem.startsWith(u8, rest, name) and std.mem.indexOfScalar(u8, " />\r\n\t", rest[name.len]) != null) return lt;
        i = lt + 1;
    }
    return null;
}

const Run = struct { from: usize, end: usize };

const Words = struct {
    arena: Allocator,
    text: std.ArrayList(u8) = .empty,
    /// Where in `text` the words of each run begin, and where that run ends in its own part.
    runs: std.ArrayList(Run) = .empty,

    fn space(self: *Words) Allocator.Error!void {
        if (self.text.items.len > 0 and self.text.items[self.text.items.len - 1] != ' ') try self.text.append(self.arena, ' ');
    }

    fn read(self: *Words, xml: []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, xml, i, '<')) |lt| {
            const close = std.mem.findScalarPos(u8, xml, lt, '>') orelse break;
            const tag = xml[lt + 1 .. close];
            i = close + 1;
            const name = tag[0 .. std.mem.indexOfAny(u8, tag, " \r\n\t") orelse tag.len];
            if (std.mem.eql(u8, name, "w:t") and tag[tag.len - 1] != '/') {
                const end = std.mem.findPos(u8, xml, i, "</w:t>") orelse break;
                const run_end = std.mem.findPos(u8, xml, end, "</w:r>") orelse break;
                try self.runs.append(self.arena, .{ .from = self.text.items.len, .end = run_end + "</w:r>".len });
                try self.plain(xml[i..end]);
                i = end + "</w:t>".len;
            } else if (std.mem.startsWith(u8, name, "w:tab") or std.mem.startsWith(u8, name, "w:br") or std.mem.eql(u8, name, "/w:p")) {
                try self.space();
            }
        }
        try self.space();
    }

    /// The characters of XML text, with spacing made even.
    fn plain(self: *Words, xml: []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < xml.len) {
            var c = xml[i];
            if (c == '&') {
                const semi = std.mem.findScalarPos(u8, xml, i, ';') orelse xml.len - 1;
                const name = xml[i + 1 .. semi];
                i = semi + 1;
                if (std.mem.eql(u8, name, "amp")) c = '&' else if (std.mem.eql(u8, name, "lt")) c = '<' else if (std.mem.eql(u8, name, "gt")) c = '>' else if (std.mem.eql(u8, name, "quot")) c = '"' else if (std.mem.eql(u8, name, "apos")) c = '\'' else if (name.len > 1 and name[0] == '#') {
                    const code = if (name[1] == 'x') std.fmt.parseInt(u21, name[2..], 16) catch continue else std.fmt.parseInt(u21, name[1..], 10) catch continue;
                    var bytes: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(code, &bytes) catch continue;
                    if (code == ' ' or code == 0xa0) try self.space() else try self.text.appendSlice(self.arena, bytes[0..n]);
                    continue;
                } else continue;
            } else i += 1;
            if (c == ' ' or c == '\n' or c == '\r' or c == '\t') try self.space() else try self.text.append(self.arena, c);
        }
    }

    /// The run holding the byte `at` of the text.
    fn runAt(self: *const Words, at: usize) ?Run {
        var found: ?Run = null;
        for (self.runs.items) |r| {
            if (r.from > at) break;
            found = r;
        }
        return found;
    }
};

// ---------------------------------------------------------------- taking out
//
// A program that saves the file again moves bookmarks and content controls about (LibreOffice does), but keeps fields.
// So what was written before is known by its fields.

const Field = struct {
    /// From the start of the run that begins it to the end of the run that ends it.
    from: usize,
    to: usize,
    /// Its instruction, as characters.
    instruction: []const u8,
};

/// The outermost fields of `xml` in order.
fn fields(arena: Allocator, xml: []const u8) Allocator.Error![]const Field {
    var out: std.ArrayList(Field) = .empty;
    const type_is = "w:fldCharType=\"";
    var i: usize = 0;
    var depth: usize = 0;
    var from: usize = 0;
    var instruction: std.ArrayList(u8) = .empty;
    while (std.mem.findScalarPos(u8, xml, i, '<')) |lt| {
        const close = std.mem.findScalarPos(u8, xml, lt, '>') orelse break;
        const tag = xml[lt + 1 .. close];
        i = close + 1;
        if (std.mem.startsWith(u8, tag, "w:fldChar ")) {
            const at = std.mem.find(u8, tag, type_is) orelse continue;
            const kind = tag[at + type_is.len ..];
            if (std.mem.startsWith(u8, kind, "begin")) {
                if (depth == 0) {
                    from = runStart(xml, lt) orelse continue;
                    instruction = .empty;
                }
                depth += 1;
            } else if (std.mem.startsWith(u8, kind, "end") and depth > 0) {
                depth -= 1;
                if (depth > 0) continue;
                const run = std.mem.findPos(u8, xml, i, "</w:r>") orelse break;
                var words: Words = .{ .arena = arena };
                try words.plain(instruction.items);
                try out.append(arena, .{ .from = from, .to = run + "</w:r>".len, .instruction = std.mem.trim(u8, words.text.items, " ") });
            }
        } else if (depth == 1 and std.mem.startsWith(u8, tag, "w:instrText") and tag[tag.len - 1] != '/') {
            // Word may split an instruction among several runs.
            const end = std.mem.findPos(u8, xml, i, "</w:instrText>") orelse break;
            try instruction.appendSlice(arena, xml[i..end]);
            i = end;
        }
    }
    return out.items;
}

fn runStart(xml: []const u8, at: usize) ?usize {
    var found: ?usize = null;
    var from: usize = at -| 4096;
    while (tagAt(xml[0..at], from, "w:r")) |i| {
        found = i;
        from = i + 1;
    }
    return found;
}

/// The argument of the switch `name` (`\\s`), in quotation marks.
fn switchValue(instruction: []const u8, name: []const u8) ?[]const u8 {
    const at = std.mem.find(u8, instruction, name) orelse return null;
    const open = std.mem.findScalarPos(u8, instruction, at, '"') orelse return null;
    const close = std.mem.findScalarPos(u8, instruction, open + 1, '"') orelse return null;
    return instruction[open + 1 .. close];
}

/// `part` without the citation marks that name an authority `whole` cites, or one the finder knows that `whole` no
/// longer holds. Marks for anything else (a book, say, marked by hand) stay.
fn withoutOldMarks(arena: Allocator, style: toa.Style, part: []const u8, whole: []const u8) Allocator.Error![]const u8 {
    var words: Words = .{ .arena = arena };
    try words.read(whole);
    const cited = try toa.gather(arena, style, words.text.items);
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0;
    for (try fields(arena, part)) |f| {
        if (!std.mem.startsWith(u8, f.instruction, "TA ")) continue;
        const name = switchValue(f.instruction, "\\s") orelse switchValue(f.instruction, "\\l") orelse continue;
        const ours = for (cited.entries) |e| {
            // A quotation mark is written curled in the field.
            if (std.mem.eql(u8, try std.mem.replaceOwned(u8, arena, e.text, "\"", "\u{201d}"), name)) break true;
        } else gone: {
            // Law the draft no longer holds. A mark for a book or article may name it otherwise than the text does.
            const named = (try toa.gather(arena, style, name)).entries;
            break :gone named.len > 0 and !std.mem.eql(u8, named[0].kind, "other") and std.mem.find(u8, words.text.items, name) == null;
        };
        if (!ours) continue;
        try out.appendSlice(arena, part[done..f.from]);
        done = f.to;
    }
    try out.appendSlice(arena, part[done..]);
    return out.items;
}

/// Without the bookmarks this put around its marks (the tags alone, not what they enclose).
fn withoutBookmarks(arena: Allocator, xml: []const u8) Allocator.Error![]const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0;
    var i: usize = 0;
    while (std.mem.findPos(u8, xml, i, "<w:bookmark")) |lt| {
        const close = std.mem.findScalarPos(u8, xml, lt, '>') orelse break;
        const tag = xml[lt..close];
        i = close + 1;
        const id = attribute(tag, "w:id") orelse continue;
        if (std.mem.startsWith(u8, tag, "<w:bookmarkStart")) {
            if (std.mem.find(u8, tag, "w:name=\"" ++ mark_prefix) == null) continue;
            try ids.append(arena, id);
        } else for (ids.items) |have| {
            if (std.mem.eql(u8, have, id)) break;
        } else continue;
        try out.appendSlice(arena, xml[done..lt]);
        done = close + 1;
        // A closing tag written out in full.
        for ([_][]const u8{ "</w:bookmarkStart>", "</w:bookmarkEnd>" }) |end| if (std.mem.startsWith(u8, xml[done..], end)) {
            done += end.len;
        };
    }
    try out.appendSlice(arena, xml[done..]);
    return out.items;
}

fn attribute(tag: []const u8, name: []const u8) ?[]const u8 {
    const at = std.mem.find(u8, tag, name) orelse return null;
    const open = std.mem.findScalarPos(u8, tag, at, '"') orelse return null;
    const close = std.mem.findScalarPos(u8, tag, open + 1, '"') orelse return null;
    return tag[open + 1 .. close];
}

/// The start of the paragraph holding byte `at`.
fn paragraphStart(xml: []const u8, at: usize) ?usize {
    var found: ?usize = null;
    var from: usize = 0;
    while (tagAt(xml[0..at], from, "w:p")) |i| {
        found = i;
        from = i + 1;
    }
    return found;
}

/// Takes out a table already there, ours or Word's own: from the first paragraph with a `TOA` field to the last, and
/// the headings just above. Says where it was.
fn withoutTable(arena: Allocator, style: toa.Style, xml: *[]const u8) Allocator.Error!?usize {
    var first: ?usize = null;
    var last: usize = 0;
    for (try fields(arena, xml.*)) |f| {
        if (!std.mem.startsWith(u8, f.instruction, "TOA ")) continue;
        if (first == null) first = paragraphStart(xml.*, f.from) orelse continue;
        const end = std.mem.findPos(u8, xml.*, f.to, "</w:p>") orelse continue;
        last = end + "</w:p>".len;
    }
    var start = first orelse return null;
    while (std.mem.endsWith(u8, xml.*[0..start], "</w:p>")) {
        const above = paragraphStart(xml.*, start) orelse break;
        var words: Words = .{ .arena = arena };
        try words.read(xml.*[above..start]);
        const said = std.mem.trim(u8, words.text.items, " ");
        const titled = std.ascii.eqlIgnoreCase(said, style.heading) or for (style.sections) |section| {
            if (std.ascii.eqlIgnoreCase(said, section.title)) break true;
        } else false;
        if (!titled) break;
        start = above;
    }
    xml.* = try std.mem.concat(arena, u8, &.{ xml.*[0..start], xml.*[last..] });
    return start;
}

/// Takes out a paragraph that says only `[[TOA]]` and says where it was.
fn withoutPlaceholder(arena: Allocator, xml: *[]const u8) Allocator.Error!?usize {
    var from: usize = 0;
    while (tagAt(xml.*, from, "w:p")) |start| {
        const end = (std.mem.findPos(u8, xml.*, start, "</w:p>") orelse break) + "</w:p>".len;
        from = start + 1;
        var words: Words = .{ .arena = arena };
        try words.read(xml.*[start..end]);
        if (!std.mem.eql(u8, std.mem.trim(u8, words.text.items, " "), placeholder)) continue;
        xml.* = try std.mem.concat(arena, u8, &.{ xml.*[0..start], xml.*[end..] });
        return start;
    }
    return null;
}

// ---------------------------------------------------------------- putting in

const Insert = struct { at: usize, text: []const u8 };

fn inserted(arena: Allocator, xml: []const u8, list: []Insert) Allocator.Error![]const u8 {
    std.mem.sort(Insert, list, {}, struct {
        fn less(_: void, a: Insert, b: Insert) bool {
            return a.at < b.at;
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0;
    for (list) |one| {
        try out.appendSlice(arena, xml[done..one.at]);
        try out.appendSlice(arena, one.text);
        done = one.at;
    }
    try out.appendSlice(arena, xml[done..]);
    return out.items;
}

fn escaped(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        // A quotation mark would end the field's argument.
        '"' => try out.appendSlice(arena, "\u{201d}"),
        0...0x1f => try out.append(arena, ' '),
        else => try out.append(arena, c),
    };
    return out.items;
}

/// A table's category is its section's place in the style, so that Word, making the table again, sorts alike.
fn category(entry: toa.Entry) usize {
    return @min(entry.section + 1, 16);
}

fn markXml(arena: Allocator, entry: toa.Entry, long: bool, number: usize) Allocator.Error![]const u8 {
    const text = try escaped(arena, entry.text);
    const argument = if (long)
        try std.fmt.allocPrint(arena, " TA \\l \"{s}\" \\s \"{s}\" \\c {d} ", .{ text, text, category(entry) })
    else
        try std.fmt.allocPrint(arena, " TA \\s \"{s}\" ", .{text});
    return std.fmt.allocPrint(arena, "<w:bookmarkStart w:id=\"{d}\" w:name=\"{s}{d}\"/><w:r><w:fldChar w:fldCharType=\"begin\"/></w:r><w:r><w:instrText xml:space=\"preserve\">{s}</w:instrText></w:r><w:r><w:fldChar w:fldCharType=\"end\"/></w:r><w:bookmarkEnd w:id=\"{d}\"/>", .{ mark_ids + number, mark_prefix, number, argument, mark_ids + number });
}

fn textRun(arena: Allocator, out: *std.ArrayList(u8), properties: []const u8, text: []const u8) Allocator.Error!void {
    try out.print(arena, "<w:r><w:rPr>{s}</w:rPr><w:t xml:space=\"preserve\">{s}</w:t></w:r>", .{ properties, try escaped(arena, text) });
}

fn tableXml(arena: Allocator, style: toa.Style, rows: []const toa.Row, own_break: bool) Allocator.Error![]const u8 {
    var x: std.ArrayList(u8) = .empty;
    try x.appendSlice(arena, "<w:p><w:pPr><w:spacing w:after=\"240\"/><w:jc w:val=\"center\"/></w:pPr>");
    try textRun(arena, &x, "<w:b/>", style.heading);
    try x.appendSlice(arena, "</w:p>");
    var i: usize = 0;
    while (i < rows.len) {
        const section = rows[i].section;
        var end = i;
        while (end < rows.len and rows[end].section == section) end += 1;
        try x.appendSlice(arena, "<w:p><w:pPr><w:keepNext/><w:spacing w:before=\"240\" w:after=\"120\"/></w:pPr>");
        try textRun(arena, &x, "<w:b/>", style.sections[section].title);
        try x.appendSlice(arena, "</w:p>");
        for (rows[i..end], i..end) |row, n| {
            try x.appendSlice(arena, "<w:p><w:pPr><w:tabs><w:tab w:val=\"right\" w:leader=\"dot\" w:pos=\"9350\"/></w:tabs><w:spacing w:after=\"120\"/><w:ind w:left=\"720\" w:right=\"1440\" w:hanging=\"720\"/></w:pPr>");
            if (n == i) try x.print(arena, "<w:r><w:fldChar w:fldCharType=\"begin\"/></w:r><w:r><w:instrText xml:space=\"preserve\"> TOA \\c \"{d}\"{s} </w:instrText></w:r><w:r><w:fldChar w:fldCharType=\"separate\"/></w:r>", .{ category(.{ .section = row.section, .text = row.text, .pages = &.{} }), if (style.passim > 0) " \\p" else "" });
            var is_cases = false;
            for (style.sections[section].holds) |k| is_cases = is_cases or std.mem.eql(u8, k, "cases");
            const name = if (is_cases and style.case_names != .plain) toa.nameLength(row.text) else 0;
            if (name > 0) try textRun(arena, &x, if (style.case_names == .italic) "<w:i/>" else "<w:u w:val=\"single\"/>", row.text[0..name]);
            try textRun(arena, &x, "", row.text[name..]);
            try x.appendSlice(arena, "<w:r><w:tab/></w:r>");
            try textRun(arena, &x, if (std.mem.eql(u8, row.pages, "passim")) "<w:i/>" else "", row.pages);
            if (n + 1 == end) try x.appendSlice(arena, "<w:r><w:fldChar w:fldCharType=\"end\"/></w:r>");
            try x.appendSlice(arena, "</w:p>");
        }
        i = end;
    }
    if (own_break) try x.appendSlice(arena, "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>");
    return x.items;
}

const testing = std.testing;

fn testStyle(a: Allocator) !toa.Style {
    var why: []const u8 = "";
    return toa.parseStyle(a, toa.builtin("michigan").?.text, &why);
}

fn para(a: Allocator, words: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<w:p><w:r><w:t xml:space=\"preserve\">{s}</w:t></w:r></w:p>", .{words});
}

fn count(text: []const u8, what: []const u8) usize {
    return std.mem.count(u8, text, what);
}

test "citations are marked, the table is written out, and doing it again changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const style = try testStyle(a);
    const doc = try std.mem.concat(a, u8, &.{
        "<w:document><w:body>",
        try para(a, "In People v Lantern, 459 Mich 23 (1998), the court applied MCL 750.81."),
        try para(a, "See Lantern, 459 Mich at 30."),
        "<w:sectPr/></w:body></w:document>",
    });
    const once = try rewrite(a, style, doc, "", "", .{});
    try testing.expectEqual(@as(usize, 2), once.entries);
    try testing.expectEqual(@as(usize, 3), once.marks);
    try testing.expectEqual(@as(usize, 1), count(once.document, " TA \\l \"People v Lantern, 459 Mich 23 (1998)\""));
    try testing.expectEqual(@as(usize, 2), count(once.document, " TOA \\c "));
    try testing.expect(std.mem.indexOf(u8, once.document, " TOA ").? < std.mem.indexOf(u8, once.document, "the court applied").?);
    const again = try rewrite(a, style, once.document, "", "", .{});
    try testing.expectEqualStrings(once.document, again.document);
}

test "the table goes where the placeholder or Word's own table was, and pages come from the PDF's entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const style = try testStyle(a);
    const cited = try para(a, "The statute, MCL 750.81, applies.");
    const paged = try toa.table(a, style, &.{ "cover", "The statute, MCL 750.81, applies." }, 2);
    for ([_][]const u8{
        try para(a, placeholder),
        "<w:p><w:r><w:fldChar w:fldCharType=\"begin\"/></w:r><w:r><w:instrText> TOA \\h \\c \"2\" </w:instrText></w:r><w:r><w:fldChar w:fldCharType=\"separate\"/></w:r><w:r><w:t>Old entry</w:t></w:r></w:p><w:p><w:r><w:fldChar w:fldCharType=\"end\"/></w:r></w:p>",
    }) |spot| {
        const doc = try std.mem.concat(a, u8, &.{ "<w:document><w:body>", try para(a, "Cover"), spot, cited, "</w:body></w:document>" });
        const got = try rewrite(a, style, doc, "", "", .{ .paged = paged });
        try testing.expect(std.mem.indexOf(u8, got.document, placeholder) == null);
        try testing.expect(std.mem.indexOf(u8, got.document, "Old entry") == null);
        try testing.expect(std.mem.indexOf(u8, got.document, "Cover").? < std.mem.indexOf(u8, got.document, " TOA ").?);
        try testing.expect(std.mem.indexOf(u8, got.document, "<w:t xml:space=\"preserve\">1</w:t>") != null);
        try testing.expect(std.mem.indexOf(u8, got.document, "w:type=\"page\"") == null);
    }
}

test "footnotes are marked too; a mark for something else stays, and one for the same authority is not doubled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const style = try testStyle(a);
    // Saved by another program: the instruction without its outer spaces, its quotation marks as entities.
    const mark = "<w:r><w:fldChar w:fldCharType=\"begin\"></w:fldChar></w:r><w:r><w:instrText>TA \\s &quot;{s}&quot;</w:instrText></w:r><w:r><w:fldChar w:fldCharType=\"end\"/></w:r>";
    const doc = try std.fmt.allocPrint(a, "<w:document><w:body><w:p><w:r><w:t>MCL 750.81 is cited.</w:t></w:r>" ++ mark ++ mark ++ mark ++ "</w:p></w:body></w:document>", .{ "MCL 750.81", "Black's Law Dictionary", "MCL 750.999" });
    const notes = try std.mem.concat(a, u8, &.{ "<w:footnotes><w:footnote>", try para(a, "See MCL 600.5805."), "</w:footnote></w:footnotes>" });
    const ends = try std.mem.concat(a, u8, &.{ "<w:endnotes><w:endnote>", try para(a, "See MRE 404."), "</w:endnote></w:endnotes>" });
    const got = try rewrite(a, style, doc, notes, ends, .{});
    try testing.expect(std.mem.indexOf(u8, got.endnotes, " TA \\l \"MRE 404\"") != null);
    try testing.expectEqual(@as(usize, 3), got.marks);
    try testing.expectEqual(@as(usize, 1), count(got.document, "\\s \"MCL 750.81\""));
    try testing.expectEqual(@as(usize, 1), count(got.document, "Black's Law Dictionary"));
    // The draft no longer cites it, so its old mark goes.
    try testing.expectEqual(@as(usize, 0), count(got.document, "750.999"));
    try testing.expect(std.mem.indexOf(u8, got.footnotes, "MCL 600.5805") != null);
}

test "after review: a removed row is neither marked nor listed, a corrected one is both, and a written-in one is marked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const style = try testStyle(a);
    const doc = try std.mem.concat(a, u8, &.{ "<w:document><w:body>", try para(a, "MCL 750.81 and MRE 404 apply, as does the Lantern Protocol."), "</w:body></w:document>" });
    const got = try rewrite(a, style, doc, "", "", .{
        .edits = &.{
            .{ .found = "MCL 750.81", .text = "MCL 750.81a", .section = 0, .pages = "4", .keep = true },
            .{ .found = "MRE 404", .text = "MRE 404", .section = 0, .pages = "4", .keep = false },
        },
        .added = &.{.{ .section = 0, .text = "Lantern Protocol", .pages = "4" }},
    });
    try testing.expectEqual(@as(usize, 2), got.entries);
    try testing.expectEqual(@as(usize, 2), got.marks);
    try testing.expect(std.mem.indexOf(u8, got.document, " TA \\l \"MCL 750.81a\"") != null);
    try testing.expect(std.mem.indexOf(u8, got.document, " TA \\l \"Lantern Protocol\"") != null);
    try testing.expectEqual(@as(usize, 0), count(got.document, " TA \\l \"MRE 404\""));
}
