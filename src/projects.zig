//! Research projects (docs/design/research-projects.md, docs/decisions/0116): sources kept with the passage that
//! mattered and the person's note, in groups and sub-groups. One JSON file a project, readable by the server's user
//! alone. A source is a copy: the project stays readable if the library changes.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const dir_name = "projects";
pub const max_projects = 500;
pub const max_groups = 500;
pub const max_sources = 2000;
pub const max_name_bytes = 200;
/// A passage or a note.
pub const max_text_bytes = 12 * 1024;
const max_file_bytes = 32 * 1024 * 1024;

pub const Id = [16]u8;

pub const Group = struct {
    id: u32,
    name: []const u8,
    /// The group this one is in; 0 for the project itself.
    parent: u32 = 0,
};

pub const Source = struct {
    id: u32,
    group: u32 = 0,
    title: []const u8,
    /// How it is cited: `MCL 566.108`, `John 3:16`.
    cite: []const u8 = "",
    /// Where it opens: a page of this server, or a web address.
    href: []const u8 = "",
    /// The library source it came from, or the peer.
    from: []const u8 = "",
    passage: []const u8 = "",
    note: []const u8 = "",
    /// Unix seconds.
    added: i64 = 0,
    /// Where its box was put on the chart; null to let the chart place it.
    x: ?i32 = null,
    y: ?i32 = null,
};

pub const max_relations = 4000;

/// Puts `add` on the file numbered `file`, or takes away its mark number `drop`.
fn remark(arena: Allocator, p: *Project, file: u32, add: ?Mark, drop: ?usize) error{ OutOfMemory, NotFound, TooMany }!void {
    const files = try arena.dupe(File, p.files);
    for (files) |*f| {
        if (f.id != file) continue;
        var marks: std.ArrayList(Mark) = .empty;
        for (f.marks, 0..) |m, i| if (drop == null or i != drop.?) try marks.append(arena, m);
        if (drop != null and marks.items.len == f.marks.len) return error.NotFound;
        if (add) |m| {
            if (m.para == 0) return error.NotFound;
            if (marks.items.len >= max_marks) return error.TooMany;
            try marks.append(arena, .{ .para = m.para, .words = cut(m.words, 1000), .note = cut(m.note, 4000) });
        }
        f.marks = marks.items;
        p.files = files;
        return;
    }
    return error.NotFound;
}

/// The paragraphs of a text: what stands between blank lines. Marks count these.
pub fn paragraphs(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, text, "\n\n");
    while (it.next()) |raw| {
        const para = std.mem.trim(u8, raw, " \t\r\n");
        if (para.len > 0) try out.append(arena, para);
    }
    return out.items;
}

/// Whether `word` is in `text`, whatever its case.
fn has(text: []const u8, word: []const u8) bool {
    return std.ascii.findIgnoreCase(text, word) != null;
}

/// The words of `question` worth looking for: four letters or more.
pub fn questionWords(arena: Allocator, question: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeAny(u8, question, " \t\r\n.,;:?!\"'()[]");
    while (words.next()) |w| {
        if (w.len >= 4 and out.items.len < 24) try out.append(arena, w);
    }
    return out.items;
}

/// How many of `words` `text` holds.
pub fn matching(text: []const u8, words: []const []const u8) u32 {
    var n: u32 = 0;
    for (words) |w| {
        if (has(text, w)) n += 1;
    }
    return n;
}

/// The sources of `p` to read for `question`, `max` at most: those sharing most of its words, or, when none shares any
/// ("what have I gathered?"), the first.
pub fn relevant(arena: Allocator, p: Project, question: []const u8, max: usize) Allocator.Error![]const Source {
    const words = try questionWords(arena, question);
    const Scored = struct { source: Source, score: u32 };
    var scored: std.ArrayList(Scored) = .empty;
    for (p.sources) |s| {
        const score = 3 * (matching(s.title, words) + matching(s.cite, words)) + matching(s.passage, words) + matching(s.note, words);
        if (score > 0) try scored.append(arena, .{ .source = s, .score = score });
    }
    std.mem.sort(Scored, scored.items, {}, struct {
        fn more(_: void, a: Scored, b: Scored) bool {
            return a.score > b.score;
        }
    }.more);
    if (scored.items.len == 0) return p.sources[0..@min(p.sources.len, max)];
    const out = try arena.alloc(Source, @min(scored.items.len, max));
    for (out, scored.items[0..out.len]) |*o, s| o.* = s.source;
    return out;
}

/// An arrow of the chart: `from` relies on, or is otherwise tied to, `to`.
pub const Relation = struct { from: u32, to: u32, label: []const u8 = "" };

pub const max_files = 200;
/// One file kept in a project: a chart, a poster, a picture, a paper.
pub const max_file_upload = 100 * 1024 * 1024;

pub const File = struct {
    id: u32,
    name: []const u8,
    size: u64,
    added: i64 = 0,
    /// What the person marked in it (text files): the file itself is not written.
    marks: []const Mark = &.{},
    /// Highlights on the pages of a PDF, with their notes: the file itself is not written.
    spots: []const Spot = &.{},
    /// A PDF of the library read here: the document's id. Nothing is copied; only the highlights are the project's.
    library: []const u8 = "",
    /// Drafts: how many times the document server has saved it (each earlier state is kept beside it) and how many
    /// editing sessions have ended.
    version: u32 = 0,
    round: u32 = 0,
};

/// The earlier states of a draft that are kept.
pub const max_versions = 10;

pub const max_marks = 1000;
pub const max_spot_rects = 200;

/// A place on a page, in ten-thousandths of its width and height.
pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };

/// A highlight on one page of a PDF, counted from 1: the lines covered, the words under them (none for an area),
/// and a note.
pub const Spot = struct { page: u32, color: u8 = 0, rects: []const Rect = &.{}, words: []const u8 = "", note: []const u8 = "" };

/// "x,y,w,h;x,y,w,h" as rectangles inside the page; null if it is anything else.
pub fn parseRects(arena: Allocator, text: []const u8) error{OutOfMemory}!?[]const Rect {
    var out: std.ArrayList(Rect) = .empty;
    var each = std.mem.splitScalar(u8, text, ';');
    while (each.next()) |one| {
        if (out.items.len >= max_spot_rects) return null;
        var v: [4]u16 = undefined;
        var parts = std.mem.splitScalar(u8, one, ',');
        for (&v) |*n| n.* = std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch return null;
        if (parts.next() != null or v[2] == 0 or v[3] == 0 or @as(u32, v[0]) + v[2] > 10001 or @as(u32, v[1]) + v[3] > 10001) return null;
        try out.append(arena, .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] });
    }
    return out.items;
}

/// Adds `add` to the file numbered `file`, takes away spot `drop`, or with `note` rewrites spot `at`'s note.
fn respot(arena: Allocator, p: *Project, file: u32, add: ?Spot, drop: ?usize, note: ?struct { at: usize, text: []const u8 }) error{ OutOfMemory, NotFound, TooMany }!void {
    const files = try arena.dupe(File, p.files);
    for (files) |*f| {
        if (f.id != file) continue;
        var spots: std.ArrayList(Spot) = .empty;
        for (f.spots, 0..) |s, i| if (drop == null or i != drop.?) try spots.append(arena, s);
        if (drop != null and spots.items.len == f.spots.len) return error.NotFound;
        if (note) |n| {
            if (n.at >= spots.items.len) return error.NotFound;
            spots.items[n.at].note = cut(n.text, 4000);
        }
        if (add) |s| {
            if (s.page == 0 or s.rects.len == 0) return error.NotFound;
            if (spots.items.len >= max_marks) return error.TooMany;
            var new = s;
            new.color = @min(s.color, 3);
            new.words = cut(s.words, 4000);
            new.note = cut(s.note, 4000);
            try spots.append(arena, new);
        }
        f.spots = spots.items;
        p.files = files;
        return;
    }
    return error.NotFound;
}

/// A highlight or a note on one paragraph, counted from 1. Without `words` the whole paragraph is marked.
pub const Mark = struct { para: u32, words: []const u8 = "", note: []const u8 = "" };

pub const FileKind = enum {
    svg,
    png,
    jpg,
    pdf,
    md,
    txt,
    /// GIMP, Krita, Blender and FreeCAD: kept and edited, never read or shown.
    xcf,
    kra,
    blend,
    fcstd,
    /// Word processing: a docx can be written in the document server.
    docx,
    odt,
    /// Spreadsheets: kept and read, not edited here.
    xlsx,
    ods,
    /// Presentations.
    pptx,
    odp,
    /// Music: Gregorian chant for Gregorio, and scores for MuseScore.
    gabc,
    musicxml,
    mscz,
    /// Byzantine chant as Neanes saves it, plain or zipped.
    byzx,
    byz,

    pub fn contentType(self: FileKind) []const u8 {
        return switch (self) {
            .svg => "image/svg+xml",
            .png => "image/png",
            .jpg => "image/jpeg",
            .pdf => "application/pdf",
            .md, .txt, .gabc => "text/plain; charset=utf-8",
            .musicxml => "application/vnd.recordare.musicxml+xml",
            .mscz, .byzx, .byz => "application/octet-stream",
            .xcf, .kra, .blend, .fcstd => "application/octet-stream",
            .docx => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            .odt => "application/vnd.oasis.opendocument.text",
            .xlsx => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            .ods => "application/vnd.oasis.opendocument.spreadsheet",
            .pptx => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            .odp => "application/vnd.oasis.opendocument.presentation",
        };
    }

    /// Whether a document server writes it here.
    pub fn isWritable(self: FileKind) bool {
        return self == .docx or self == .xlsx or self == .pptx;
    }

    pub fn isPicture(self: FileKind) bool {
        return self == .svg or self == .png or self == .jpg;
    }
};

pub fn fileKind(name: []const u8) ?FileKind {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    const ext = name[dot + 1 ..];
    if (std.ascii.eqlIgnoreCase(ext, "jpeg")) return .jpg;
    inline for (@typeInfo(FileKind).@"enum".field_names) |f| if (std.ascii.eqlIgnoreCase(ext, f)) return @field(FileKind, f);
    return null;
}

/// Whether `data` is what its name says it is.
pub fn fits(kind: FileKind, data: []const u8) bool {
    return switch (kind) {
        .png => std.mem.startsWith(u8, data, "\x89PNG"),
        .jpg => std.mem.startsWith(u8, data, "\xff\xd8\xff"),
        .pdf => std.mem.startsWith(u8, data, "%PDF-"),
        .svg => std.mem.indexOf(u8, data[0..@min(data.len, 64 * 1024)], "<svg") != null and std.unicode.utf8ValidateSlice(data),
        .md, .txt => std.unicode.utf8ValidateSlice(data) and std.mem.indexOfScalar(u8, data, 0) == null,
        .gabc => std.unicode.utf8ValidateSlice(data) and std.mem.indexOf(u8, data, "%%") != null,
        .musicxml => std.unicode.utf8ValidateSlice(data) and std.mem.indexOf(u8, data[0..@min(data.len, 64 * 1024)], "<score-") != null,
        .byzx => std.unicode.utf8ValidateSlice(data) and std.mem.indexOf(u8, data, "\"staff\"") != null,
        .xcf => std.mem.startsWith(u8, data, "gimp xcf"),
        // All zip files.
        .mscz, .byz, .kra, .fcstd, .docx, .odt, .xlsx, .ods, .pptx, .odp => std.mem.startsWith(u8, data, "PK\x03\x04"),
        // Plain, or compressed with zstd or gzip as Blender saves it.
        .blend => std.mem.startsWith(u8, data, "BLENDER") or std.mem.startsWith(u8, data, "\x28\xb5\x2f\xfd") or std.mem.startsWith(u8, data, "\x1f\x8b"),
    };
}

/// What a person wrote in a project, in Markdown. Notes go inside one another.
pub const Note = struct {
    id: u32,
    title: []const u8,
    text: []const u8 = "",
    /// The note this one is under; 0 for none.
    parent: u32 = 0,
    updated: i64 = 0,
};
pub const max_notes = 500;
pub const max_note_bytes = 32 * 1024;

pub const Project = struct {
    title: []const u8,
    updated: i64 = 0,
    /// The last number given to a group or source.
    last: u32 = 0,
    groups: []const Group = &.{},
    sources: []const Source = &.{},
    files: []const File = &.{},
    relations: []const Relation = &.{},
    notes: []const Note = &.{},

    pub fn note(self: Project, id: u32) ?Note {
        for (self.notes) |n| if (n.id == id) return n;
        return null;
    }

    pub fn source(self: Project, id: u32) ?Source {
        for (self.sources) |s| if (s.id == id) return s;
        return null;
    }

    pub fn file(self: Project, id: u32) ?File {
        for (self.files) |f| if (f.id == id) return f;
        return null;
    }

    pub fn group(self: Project, id: u32) ?Group {
        for (self.groups) |g| if (g.id == id) return g;
        return null;
    }
};

pub const Listed = struct { id: Id, title: []const u8, updated: i64, sources: usize };

pub const Change = union(enum) {
    rename: []const u8,
    add_group: struct { name: []const u8, parent: u32 },
    rename_group: struct { id: u32, name: []const u8 },
    /// What was in it moves up to the group it was in.
    remove_group: u32,
    add_source: Source,
    edit_source: struct { id: u32, group: u32, cite: []const u8, passage: []const u8, note: []const u8 },
    remove_source: u32,
    add_mark: struct { file: u32, mark: Mark },
    remove_mark: struct { file: u32, at: usize },
    add_spot: struct { file: u32, spot: Spot },
    /// A library document to read in the project; nothing if it is there already.
    add_library: struct { doc: []const u8, name: []const u8, added: i64 = 0 },
    remove_spot: struct { file: u32, at: usize },
    note_spot: struct { file: u32, at: usize, note: []const u8 },
    /// Puts words at the end of a note; number 0 makes a new one with that title.
    append_note: Note,
    add_relation: Relation,
    add_note: Note,
    /// Replaces the title, words and place of the note with that number.
    edit_note: Note,
    /// The notes under it move up to where it was.
    remove_note: u32,
    /// A chart from elsewhere: its boxes as sources of a new group, placed as they stood, and its arrows.
    import: struct { name: []const u8, boxes: []const Source, arrows: []const Relation },
    remove_relation: struct { from: u32, to: u32 },
    /// Boxes put somewhere on the chart, or all let go of again.
    place: []const @import("chart.zig").Place,
    unplace,
};

pub const AddError = Error || error{ Unsupported, TooLarge };

pub const Error = error{ Io, OutOfMemory, NotFound, Empty, TooMany };

/// Line ends made plain, and a title taken from the first line when none was given. Words that do not fit are
/// refused, never cut.
fn tidyNote(arena: Allocator, n: Note) Error!Note {
    const text = std.mem.trim(u8, try std.mem.replaceOwned(u8, arena, n.text, "\r\n", "\n"), "\n");
    if (text.len > max_note_bytes) return error.TooMany;
    var title = cut(n.title, max_name_bytes);
    if (title.len == 0) title = cut(std.mem.trimStart(u8, text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len], "# "), max_name_bytes);
    if (title.len == 0) return error.Empty;
    var out = n;
    out.title = title;
    out.text = text;
    return out;
}

/// `text` trimmed and cut to `max` bytes, on a character boundary.
fn cut(text: []const u8, max: usize) []const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    var end = @min(t.len, max);
    while (end > 0 and end < t.len and (t[end] & 0xC0) == 0x80) end -= 1;
    return t[0..end];
}

/// Only a page of this server or a web address is kept as a link.
pub fn safeHref(href: []const u8) bool {
    if (href.len > 2000) return false;
    for (href) |b| if (b <= 0x20 or b == 0x7f or b == '\\') return false;
    return std.mem.startsWith(u8, href, "/doc/") or std.mem.startsWith(u8, href, "http://") or std.mem.startsWith(u8, href, "https://");
}

fn tidy(s: Source) Source {
    var out = s;
    out.title = cut(s.title, 500);
    out.cite = cut(s.cite, max_name_bytes);
    out.href = if (safeHref(s.href)) s.href else "";
    out.from = cut(s.from, max_name_bytes);
    out.passage = cut(s.passage, max_text_bytes);
    out.note = cut(s.note, max_text_bytes);
    return out;
}

/// `project` with `change` made to it.
pub fn apply(arena: Allocator, project: Project, change: Change) Error!Project {
    var p = project;
    var groups: std.ArrayList(Group) = .empty;
    try groups.appendSlice(arena, p.groups);
    var sources: std.ArrayList(Source) = .empty;
    try sources.appendSlice(arena, p.sources);
    var notes: std.ArrayList(Note) = .empty;
    try notes.appendSlice(arena, p.notes);
    switch (change) {
        .add_note => |n| {
            if (notes.items.len >= max_notes) return error.TooMany;
            if (n.parent != 0 and p.note(n.parent) == null) return error.NotFound;
            var new = try tidyNote(arena, n);
            p.last += 1;
            new.id = p.last;
            try notes.append(arena, new);
        },
        .add_library => |l| for (p.files) |f| {
            if (std.mem.eql(u8, f.library, l.doc)) break;
        } else {
            if (p.files.len >= max_files) return error.TooMany;
            var name = cut(l.name, max_name_bytes - ".pdf".len);
            if (name.len == 0) name = "document";
            p.last += 1;
            const files = try arena.alloc(File, p.files.len + 1);
            @memcpy(files[0..p.files.len], p.files);
            files[p.files.len] = .{ .id = p.last, .name = try std.mem.concat(arena, u8, &.{ name, ".pdf" }), .size = 0, .added = l.added, .library = l.doc };
            p.files = files;
        },
        .add_spot => |s| try respot(arena, &p, s.file, s.spot, null, null),
        .remove_spot => |s| try respot(arena, &p, s.file, null, s.at, null),
        .note_spot => |s| try respot(arena, &p, s.file, null, null, .{ .at = s.at, .text = s.note }),
        .append_note => |n| {
            if (n.id == 0) {
                if (notes.items.len >= max_notes) return error.TooMany;
                var new = try tidyNote(arena, n);
                p.last += 1;
                new.id = p.last;
                try notes.append(arena, new);
            } else for (notes.items) |*have| {
                if (have.id != n.id) continue;
                var more = have.*;
                more.text = try std.mem.concat(arena, u8, &.{ have.text, if (have.text.len > 0) "\n\n" else "", n.text });
                more.updated = n.updated;
                have.* = try tidyNote(arena, more);
                break;
            } else return error.NotFound;
        },
        .edit_note => |n| {
            // Not under itself, or under one of its own.
            var up = n.parent;
            var steps: usize = 0;
            while (up != 0) : (steps += 1) {
                if (up == n.id or steps > max_notes) return error.NotFound;
                up = (p.note(up) orelse return error.NotFound).parent;
            }
            for (notes.items) |*have| {
                if (have.id == n.id) {
                    have.* = try tidyNote(arena, n);
                    break;
                }
            } else return error.NotFound;
        },
        .remove_note => |id| {
            const gone = p.note(id) orelse return error.NotFound;
            var i: usize = 0;
            while (i < notes.items.len) {
                if (notes.items[i].id == id) {
                    _ = notes.orderedRemove(i);
                    continue;
                }
                if (notes.items[i].parent == id) notes.items[i].parent = gone.parent;
                i += 1;
            }
        },
        .rename => |t| {
            p.title = cut(t, max_name_bytes);
            if (p.title.len == 0) return error.Empty;
        },
        .add_group => |g| {
            const name = cut(g.name, max_name_bytes);
            if (name.len == 0) return error.Empty;
            if (groups.items.len >= max_groups) return error.TooMany;
            if (g.parent != 0 and p.group(g.parent) == null) return error.NotFound;
            p.last += 1;
            try groups.append(arena, .{ .id = p.last, .name = name, .parent = g.parent });
        },
        .rename_group => |g| {
            const name = cut(g.name, max_name_bytes);
            if (name.len == 0) return error.Empty;
            for (groups.items) |*have| {
                if (have.id == g.id) {
                    have.name = name;
                    break;
                }
            } else return error.NotFound;
        },
        .remove_group => |id| {
            const gone = p.group(id) orelse return error.NotFound;
            var i: usize = 0;
            while (i < groups.items.len) {
                if (groups.items[i].id == id) {
                    _ = groups.orderedRemove(i);
                    continue;
                }
                if (groups.items[i].parent == id) groups.items[i].parent = gone.parent;
                i += 1;
            }
            for (sources.items) |*s| if (s.group == id) {
                s.group = gone.parent;
            };
        },
        .add_source => |s| {
            var new = tidy(s);
            if (new.title.len == 0) new.title = new.cite;
            if (new.title.len == 0) return error.Empty;
            if (sources.items.len >= max_sources) return error.TooMany;
            if (new.group != 0 and p.group(new.group) == null) new.group = 0;
            p.last += 1;
            new.id = p.last;
            try sources.append(arena, new);
        },
        .edit_source => |e| {
            for (sources.items) |*s| {
                if (s.id != e.id) continue;
                s.group = if (e.group != 0 and p.group(e.group) == null) s.group else e.group;
                s.cite = cut(e.cite, max_name_bytes);
                s.passage = cut(e.passage, max_text_bytes);
                s.note = cut(e.note, max_text_bytes);
                break;
            } else return error.NotFound;
        },
        .remove_source => |id| {
            for (sources.items, 0..) |s, i| {
                if (s.id != id) continue;
                _ = sources.orderedRemove(i);
                break;
            } else return error.NotFound;
            var kept: std.ArrayList(Relation) = .empty;
            for (p.relations) |r| if (r.from != id and r.to != id) try kept.append(arena, r);
            p.relations = kept.items;
        },
        .add_mark => |new| try remark(arena, &p, new.file, new.mark, null),
        .remove_mark => |gone| try remark(arena, &p, gone.file, null, gone.at),
        .import => |in| {
            if (in.boxes.len == 0) return error.Empty;
            if (groups.items.len >= max_groups or sources.items.len + in.boxes.len > max_sources or p.relations.len + in.arrows.len > max_relations) return error.TooMany;
            p.last += 1;
            const group = p.last;
            const name = cut(in.name, max_name_bytes);
            try groups.append(arena, .{ .id = group, .name = if (name.len > 0) name else "Imported chart", .parent = 0 });
            const ids = try arena.alloc(u32, in.boxes.len);
            for (in.boxes, ids) |box, *id| {
                var new = tidy(box);
                if (new.title.len == 0) new.title = "(untitled)";
                new.group = group;
                p.last += 1;
                new.id = p.last;
                id.* = new.id;
                try sources.append(arena, new);
            }
            // An arrow names its boxes by their places in the list.
            var relations: std.ArrayList(Relation) = .empty;
            try relations.appendSlice(arena, p.relations);
            for (in.arrows) |a| {
                if (a.from >= ids.len or a.to >= ids.len or a.from == a.to) continue;
                try relations.append(arena, .{ .from = ids[a.from], .to = ids[a.to], .label = cut(a.label, 60) });
            }
            p.relations = relations.items;
        },
        .add_relation => |new| {
            if (new.from == new.to or p.source(new.from) == null or p.source(new.to) == null) return error.NotFound;
            if (p.relations.len >= max_relations) return error.TooMany;
            var kept: std.ArrayList(Relation) = .empty;
            for (p.relations) |r| if (r.from != new.from or r.to != new.to) try kept.append(arena, r);
            try kept.append(arena, .{ .from = new.from, .to = new.to, .label = cut(new.label, 60) });
            p.relations = kept.items;
        },
        .remove_relation => |gone| {
            var kept: std.ArrayList(Relation) = .empty;
            for (p.relations) |r| if (r.from != gone.from or r.to != gone.to) try kept.append(arena, r);
            if (kept.items.len == p.relations.len) return error.NotFound;
            p.relations = kept.items;
        },
        .place => |at| for (at) |place| {
            for (sources.items) |*s| if (s.id == place.source) {
                s.x = std.math.clamp(place.x, 0, 100_000);
                s.y = std.math.clamp(place.y, 0, 100_000);
            };
        },
        .unplace => for (sources.items) |*s| {
            s.x = null;
            s.y = null;
        },
    }
    p.groups = groups.items;
    p.sources = sources.items;
    p.notes = notes.items;
    return p;
}

pub const Store = struct {
    io: Io,
    /// `data_dir/projects`, or an account's folder in it.
    dir: []const u8,
    mutex: Io.Mutex = .init,
    /// Used instead of `mutex` by stores made for one request.
    shared: ?*Io.Mutex = null,

    fn lock(self: *Store) *Io.Mutex {
        const m = self.shared orelse &self.mutex;
        m.lockUncancelable(self.io);
        return m;
    }

    pub fn validId(id: []const u8) bool {
        if (id.len != @sizeOf(Id)) return false;
        for (id) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
        return true;
    }

    fn pathOf(self: *const Store, arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}.json", .{ self.dir, id });
    }

    fn read(self: *Store, arena: Allocator, id: []const u8) Allocator.Error!?Project {
        if (!validId(id)) return null;
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, try self.pathOf(arena, id), arena, .limited(max_file_bytes)) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else null;
        };
        return std.json.parseFromSliceLeaky(Project, arena, bytes, .{ .ignore_unknown_fields = true }) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else null;
        };
    }

    /// Written whole to a new file and renamed over the old one.
    fn write(self: *Store, arena: Allocator, id: []const u8, project: Project) Error!void {
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, self.dir) catch return error.Io;
        const path = try self.pathOf(arena, id);
        const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{path});
        const bytes = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(project, .{})});
        if (bytes.len > max_file_bytes) return error.TooMany;
        {
            const f = cwd.createFile(self.io, tmp, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
            defer f.close(self.io);
            f.setPermissions(self.io, Io.File.Permissions.fromMode(0o600)) catch return error.Io;
            f.writePositionalAll(self.io, bytes, 0) catch return error.Io;
        }
        cwd.rename(tmp, cwd, path, self.io) catch return error.Io;
    }

    pub fn load(self: *Store, arena: Allocator, id: []const u8) Allocator.Error!?Project {
        const held = self.lock();
        defer held.unlock(self.io);
        return self.read(arena, id);
    }

    /// Every project, the latest changed first.
    pub fn list(self: *Store, arena: Allocator) Allocator.Error![]const Listed {
        const held = self.lock();
        defer held.unlock(self.io);
        return self.listHeld(arena);
    }

    fn listHeld(self: *Store, arena: Allocator) Allocator.Error![]const Listed {
        var out: std.ArrayList(Listed) = .empty;
        var dir = Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return &.{};
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name = entry.name[0 .. entry.name.len - ".json".len];
            const p = try self.read(arena, name) orelse continue;
            var id: Id = undefined;
            @memcpy(&id, name);
            try out.append(arena, .{ .id = id, .title = p.title, .updated = p.updated, .sources = p.sources.len });
        }
        std.mem.sort(Listed, out.items, {}, struct {
            fn later(_: void, a: Listed, b: Listed) bool {
                return a.updated > b.updated;
            }
        }.later);
        return out.items;
    }

    pub fn create(self: *Store, arena: Allocator, title: []const u8, now: i64) Error!Id {
        const name = cut(title, max_name_bytes);
        if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return error.Empty;
        const held = self.lock();
        defer held.unlock(self.io);
        // Nothing is removed to make room: research is not thrown away.
        if ((try self.listHeld(arena)).len >= max_projects) return error.TooMany;
        var fresh: [8]u8 = undefined;
        self.io.randomSecure(&fresh) catch return error.Io;
        const id = std.fmt.bytesToHex(fresh, .lower);
        try self.write(arena, &id, .{ .title = name, .updated = now });
        return id;
    }

    pub fn change(self: *Store, arena: Allocator, id: []const u8, what: Change, now: i64) Error!void {
        const held = self.lock();
        defer held.unlock(self.io);
        const project = try self.read(arena, id) orelse return error.NotFound;
        var next = try apply(arena, project, what);
        next.updated = now;
        try self.write(arena, id, next);
    }

    fn filesDir(self: *const Store, arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}.files", .{ self.dir, id });
    }

    /// Where the file `n` of project `id` is: numbered, never under the name it was sent with.
    pub fn filePath(self: *const Store, arena: Allocator, id: []const u8, n: u32) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}.files/{d}", .{ self.dir, id, n });
    }

    /// The bytes of every file in every project of this store.
    fn usedHeld(self: *Store, arena: Allocator) Allocator.Error!u64 {
        var sum: u64 = 0;
        for (try self.listHeld(arena)) |l| {
            const p = try self.read(arena, &l.id) orelse continue;
            for (p.files) |f| sum +|= f.size;
        }
        return sum;
    }

    /// Keeps `data` in the project, if its files all together stay within `space` bytes. The new file's number.
    pub fn addFile(self: *Store, arena: Allocator, id: []const u8, sent_name: []const u8, data: []const u8, space: u64, now: i64) AddError!u32 {
        var name = sent_name;
        if (std.mem.lastIndexOfAny(u8, name, "/\\")) |at| name = name[at + 1 ..];
        name = cut(name, max_name_bytes);
        if (!std.unicode.utf8ValidateSlice(name)) return error.Empty;
        const kind = fileKind(name) orelse return error.Unsupported;
        if (data.len > max_file_upload) return error.TooLarge;
        if (!fits(kind, data)) return error.Unsupported;
        const held = self.lock();
        defer held.unlock(self.io);
        var project = try self.read(arena, id) orelse return error.NotFound;
        if (project.files.len >= max_files or try self.usedHeld(arena) +| data.len > space) return error.TooMany;
        project.last += 1;
        const n = project.last;
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, try self.filesDir(arena, id)) catch return error.Io;
        const path = try self.filePath(arena, id, n);
        {
            const f = cwd.createFile(self.io, path, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
            defer f.close(self.io);
            f.writePositionalAll(self.io, data, 0) catch return error.Io;
        }
        var files: std.ArrayList(File) = .empty;
        try files.appendSlice(arena, project.files);
        try files.append(arena, .{ .id = n, .name = name, .size = data.len, .added = now });
        project.files = files.items;
        project.updated = now;
        try self.write(arena, id, project);
        return n;
    }

    pub fn readFile(self: *Store, arena: Allocator, id: []const u8, n: u32) Allocator.Error!?[]const u8 {
        if (!validId(id)) return null;
        return Io.Dir.cwd().readFileAlloc(self.io, try self.filePath(arena, id, n), arena, .limited(max_file_upload + 1)) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else null;
        };
    }

    pub fn removeFile(self: *Store, arena: Allocator, id: []const u8, n: u32, now: i64) Error!void {
        const held = self.lock();
        defer held.unlock(self.io);
        var project = try self.read(arena, id) orelse return error.NotFound;
        var files: std.ArrayList(File) = .empty;
        var gone_versions: u32 = 0;
        for (project.files) |f| {
            if (f.id != n) try files.append(arena, f) else gone_versions = f.version;
        }
        if (files.items.len == project.files.len) return error.NotFound;
        project.files = files.items;
        project.updated = now;
        try self.write(arena, id, project);
        const path = try self.filePath(arena, id, n);
        Io.Dir.cwd().deleteFile(self.io, path) catch {};
        var v: u32 = 0;
        while (v <= gone_versions) : (v += 1) Io.Dir.cwd().deleteFile(self.io, try std.fmt.allocPrint(arena, "{s}.v{d}", .{ path, v })) catch {};
    }

    /// Where the state of a draft before its save number `v + 1` is.
    pub fn versionPath(self: *const Store, arena: Allocator, id: []const u8, n: u32, v: u32) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}.v{d}", .{ try self.filePath(arena, id, n), v });
    }

    /// A draft as the document server saved it. What was there is kept beside it. A save is not refused for lack of
    /// space, since the work would be lost; over `space`, only the one state before this is kept. `ended` when every
    /// editor has left. With `apart`, a state younger than that many seconds past the last one kept is not kept too:
    /// an editor that saves by itself every few minutes would otherwise leave nothing old.
    pub fn saveDraft(self: *Store, arena: Allocator, id: []const u8, n: u32, data: []const u8, space: u64, ended: bool, apart: i64, now: i64) AddError!void {
        if (data.len > max_file_upload) return error.TooLarge;
        if (!fits(.docx, data)) return error.Unsupported; // any office file: a zip
        const held = self.lock();
        defer held.unlock(self.io);
        var project = try self.read(arena, id) orelse return error.NotFound;
        const files = try arena.dupe(File, project.files);
        const file = for (files) |*f| {
            if (f.id == n and (fileKind(f.name) orelse FileKind.txt).isWritable()) break f;
        } else return error.NotFound;
        const cwd = Io.Dir.cwd();
        const path = try self.filePath(arena, id, n);
        const before = cwd.readFileAlloc(self.io, path, arena, .limited(max_file_upload + 1)) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else error.Io;
        };
        if (!std.mem.eql(u8, before, data)) {
            const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{path});
            {
                const f = cwd.createFile(self.io, tmp, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
                defer f.close(self.io);
                f.writePositionalAll(self.io, data, 0) catch return error.Io;
            }
            const young = apart > 0 and file.version > 0 and blk: {
                const kept = cwd.statFile(self.io, try self.versionPath(arena, id, n, file.version - 1), .{}) catch break :blk false;
                break :blk now - kept.mtime.toSeconds() < apart;
            };
            if (!young) {
                cwd.rename(path, cwd, try self.versionPath(arena, id, n, file.version), self.io) catch return error.Io;
                file.version += 1;
            }
            cwd.rename(tmp, cwd, path, self.io) catch return error.Io;
            const over = try self.usedHeld(arena) -| file.size +| data.len > space;
            const keep: u32 = if (over) 1 else max_versions;
            var v = file.version -| (max_versions + 1);
            while (v < file.version -| keep) : (v += 1) cwd.deleteFile(self.io, try self.versionPath(arena, id, n, v)) catch {};
            file.size = data.len;
        }
        if (ended) file.round += 1;
        project.files = files;
        project.updated = now;
        try self.write(arena, id, project);
    }

    pub fn delete(self: *Store, arena: Allocator, id: []const u8) Allocator.Error!bool {
        if (!validId(id)) return false;
        const held = self.lock();
        defer held.unlock(self.io);
        Io.Dir.cwd().deleteFile(self.io, try self.pathOf(arena, id)) catch return false;
        Io.Dir.cwd().deleteTree(self.io, try self.filesDir(arena, id)) catch {};
        return true;
    }
};

/// The project as a Markdown file, to read or take elsewhere.
pub fn markdown(arena: Allocator, project: Project) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    write(&aw.writer, project) catch return error.OutOfMemory;
    return aw.written();
}

fn write(w: *std.Io.Writer, p: Project) std.Io.Writer.Error!void {
    try w.print("# {s}\n", .{p.title});
    try writeSources(w, p, 0);
    try writeGroups(w, p, 0, 2);
    if (p.notes.len > 0) try w.writeAll("\n## Notes\n");
    try writeNotes(w, p, 0, 3);
    if (p.files.len > 0) try w.writeAll("\n## Files\n\n");
    for (p.files) |f| {
        try w.print("- {s}\n", .{f.name});
        for (f.marks) |m| {
            try w.print("  - paragraph {d}", .{m.para});
            if (m.words.len > 0) try w.print(", “{s}”", .{m.words});
            if (m.note.len > 0) try w.print(": {s}", .{m.note});
            try w.writeByte('\n');
        }
        for (f.spots) |m| {
            try w.print("  - page {d}", .{m.page});
            if (m.words.len > 0) try w.print(", “{s}”", .{m.words});
            if (m.note.len > 0) try w.print(": {s}", .{m.note});
            try w.writeByte('\n');
        }
    }
}

fn writeNotes(w: *std.Io.Writer, p: Project, parent: u32, level: usize) std.Io.Writer.Error!void {
    if (level > max_notes) return;
    for (p.notes) |n| {
        if (n.parent != parent) continue;
        try w.writeByte('\n');
        for (0..@min(level, 6)) |_| try w.writeByte('#');
        try w.print(" {s}\n", .{n.title});
        if (n.text.len > 0) try w.print("\n{s}\n", .{n.text});
        try writeNotes(w, p, n.id, level + 1);
    }
}

fn writeGroups(w: *std.Io.Writer, p: Project, parent: u32, level: usize) std.Io.Writer.Error!void {
    // Bounded, in case a file edited by hand has groups inside each other.
    if (level > max_groups) return;
    for (p.groups) |g| {
        if (g.parent != parent) continue;
        try w.writeByte('\n');
        for (0..@min(level, 6)) |_| try w.writeByte('#');
        try w.print(" {s}\n", .{g.name});
        try writeSources(w, p, g.id);
        try writeGroups(w, p, g.id, level + 1);
    }
}

fn writeSources(w: *std.Io.Writer, p: Project, group: u32) std.Io.Writer.Error!void {
    for (p.sources) |s| {
        if (s.group != group) continue;
        try w.print("\n- **{s}**", .{if (s.cite.len > 0) s.cite else s.title});
        if (s.cite.len > 0 and !std.mem.eql(u8, s.cite, s.title)) try w.print(": {s}", .{s.title});
        if (s.href.len > 0) try w.print(" <{s}>", .{s.href});
        try w.writeByte('\n');
        if (s.passage.len > 0) {
            try w.writeByte('\n');
            var lines = std.mem.splitScalar(u8, s.passage, '\n');
            while (lines.next()) |line| try w.print("  > {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
        }
        if (s.note.len > 0) {
            try w.writeByte('\n');
            var lines = std.mem.splitScalar(u8, s.note, '\n');
            while (lines.next()) |line| try w.print("  {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
        }
    }
}

const max_excerpt_bytes = 2000;

/// The passage that begins at `at`: up to the next numbered line (the next verse or paragraph) or two empty lines.
pub fn excerpt(text: []const u8, at: usize) []const u8 {
    if (at >= text.len) return "";
    var end = at;
    var empty: usize = 0;
    var line = at;
    while (line < text.len and line - at < max_excerpt_bytes) {
        const stop = std.mem.indexOfScalarPos(u8, text, line, '\n') orelse text.len;
        const s = std.mem.trim(u8, text[line..stop], " \t\r\x0c");
        if (s.len == 0) {
            empty += 1;
            if (empty == 2) break;
        } else {
            if (line != at and std.ascii.isDigit(s[0])) break;
            empty = 0;
            end = stop;
        }
        line = stop + 1;
    }
    return cut(text[at..end], max_excerpt_bytes);
}

const testing = std.testing;

test "a project keeps groups inside groups, and removing one keeps what was in it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/projects", .{tmp.sub_path}) };
    const id = try store.create(a, "  Right to travel ", 100);
    try testing.expectError(error.Empty, store.create(a, "   ", 100));
    try store.change(a, &id, .{ .add_group = .{ .name = "Michigan", .parent = 0 } }, 101);
    try store.change(a, &id, .{ .add_group = .{ .name = "Appeals", .parent = 1 } }, 102);
    try store.change(a, &id, .{ .add_source = .{ .id = 0, .group = 2, .title = "A case", .cite = "1 Mich. 1", .href = "javascript:alert(1)", .passage = "held\nthat", .note = "check" } }, 103);
    try store.change(a, &id, .{ .remove_group = 1 }, 104);
    const p = (try store.load(a, &id)).?;
    try testing.expectEqualStrings("Right to travel", p.title);
    try testing.expectEqual(@as(u32, 0), p.group(2).?.parent);
    try testing.expectEqual(@as(u32, 2), p.sources[0].group);
    try testing.expectEqualStrings("", p.sources[0].href);
    const md = try markdown(a, p);
    try testing.expect(std.mem.indexOf(u8, md, "## Appeals\n\n- **1 Mich. 1**: A case\n\n  > held\n  > that\n\n  check\n") != null);
    try testing.expectError(error.NotFound, store.change(a, &id, .{ .remove_source = 99 }, 105));
    try testing.expectError(error.NotFound, store.change(a, "../../etc/passwd", .{ .remove_source = 1 }, 105));
    const st = try Io.Dir.cwd().statFile(testing.io, try store.pathOf(a, &id), .{});
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st.permissions.toMode())) & 0o077);
    try testing.expectEqual(@as(usize, 1), (try store.list(a)).len);
    try testing.expect(try store.delete(a, &id));
}

test "a passage ends before the next verse or the footnotes" {
    const text = "  16 For God so loved the world,\n  that he gave his Son.\n  17 For God sent not.\n";
    try testing.expectEqualStrings("16 For God so loved the world,\n  that he gave his Son.", excerpt(text, 0));
    try testing.expectEqualStrings("Held.\n\nSo ordered.", excerpt("Held.\n\nSo ordered.\n\n\nFootnotes", 0));
    try testing.expectEqualStrings("", excerpt("x", 5));
}

test "files are kept by number within the account's space, and go with the project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: Store = .{ .io = std.testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    const id = try store.create(a, "Charts", 1);
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"/>";
    const n = try store.addFile(a, &id, "../../My chart.SVG", svg, 1000, 2);
    try std.testing.expectEqualStrings("My chart.SVG", (try store.load(a, &id)).?.file(n).?.name);
    try std.testing.expectEqualStrings(svg, (try store.readFile(a, &id, n)).?);
    try std.testing.expectError(error.Unsupported, store.addFile(a, &id, "x.exe", svg, 1000, 2));
    try std.testing.expectError(error.Unsupported, store.addFile(a, &id, "x.png", svg, 1000, 2));
    try std.testing.expectError(error.TooMany, store.addFile(a, &id, "more.svg", svg, 60, 2));
    try store.removeFile(a, &id, n, 3);
    try std.testing.expect(try store.readFile(a, &id, n) == null);
    const again = try store.addFile(a, &id, "a.svg", svg, 1000, 4);
    try std.testing.expect(again != n);
    try std.testing.expect(try store.delete(a, &id));
    try std.testing.expect(try store.readFile(a, &id, again) == null);
}

test "a question reads the project's sources that share its words, or the first when none does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: Project = .{ .title = "t", .sources = &.{ .{ .id = 1, .title = "Fishing licences" }, .{ .id = 2, .title = "A case", .passage = "the right to TRAVEL freely" }, .{ .id = 3, .title = "Travel and highways" } } };
    const found = try relevant(a, p, "Is there a right to travel?", 5);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqual(@as(u32, 3), found[0].id);
    try std.testing.expectEqual(@as(usize, 2), (try relevant(a, p, "why?", 2)).len);
}

test "marks are kept with a file and counted by its paragraphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 2), (try paragraphs(a, "one\n\n\n\n two \n")).len);
    var p: Project = .{ .title = "t", .files = &.{.{ .id = 7, .name = "a.md", .size = 1 }} };
    try remark(a, &p, 7, .{ .para = 2, .words = "two", .note = "n" }, null);
    try std.testing.expectEqual(@as(usize, 1), p.files[0].marks.len);
    try std.testing.expectError(error.NotFound, remark(a, &p, 7, .{ .para = 0 }, null));
    try remark(a, &p, 7, null, 0);
    try std.testing.expectEqual(@as(usize, 0), p.files[0].marks.len);
    try std.testing.expectError(error.NotFound, remark(a, &p, 7, null, 0));
}

test "notes nest, take their title from the first line, are never cut, and cannot go under themselves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Project = .{ .title = "Invented" };
    p = try apply(a, p, .{ .add_note = .{ .id = 0, .title = "", .text = "# Standing\r\n\r\nWho may sue." } });
    try std.testing.expectEqualStrings("Standing", p.notes[0].title);
    try std.testing.expectEqualStrings("# Standing\n\nWho may sue.", p.notes[0].text);
    p = try apply(a, p, .{ .add_note = .{ .id = 0, .title = "Injury", .parent = 1 } });
    p = try apply(a, p, .{ .add_note = .{ .id = 0, .title = "Economic", .parent = 2 } });
    try std.testing.expectError(error.NotFound, apply(a, p, .{ .edit_note = .{ .id = 1, .title = "Standing", .parent = 3 } }));
    const long = try a.alloc(u8, max_note_bytes + 1);
    @memset(long, 'x');
    try std.testing.expectError(error.TooMany, apply(a, p, .{ .add_note = .{ .id = 0, .title = "Long", .text = long } }));
    const out = try markdown(a, p);
    try std.testing.expect(std.mem.indexOf(u8, out, "\n#### Injury\n") != null);
    p = try apply(a, p, .{ .remove_note = 2 });
    try std.testing.expectEqual(@as(u32, 1), p.note(3).?.parent);
}

test "highlights on a PDF are kept with the file, and a passage goes to the end of a note" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Project = .{ .title = "Invented", .files = &.{.{ .id = 1, .name = "a.pdf", .size = 1 }} };
    const rects = (try parseRects(a, "100,200,300,40;100,250,120,40")).?;
    try std.testing.expectEqual(@as(usize, 2), rects.len);
    for ([_][]const u8{ "", "1,2,3", "1,2,3,4,5", "9000,1,2000,5", "1,1,0,5", "-1,1,2,2" }) |bad| try std.testing.expect(try parseRects(a, bad) == null);
    p = try apply(a, p, .{ .add_spot = .{ .file = 1, .spot = .{ .page = 2, .color = 9, .rects = rects, .words = " heard " } } });
    try std.testing.expectEqualStrings("heard", p.files[0].spots[0].words);
    try std.testing.expectEqual(@as(u8, 3), p.files[0].spots[0].color);
    p = try apply(a, p, .{ .note_spot = .{ .file = 1, .at = 0, .note = "Why it matters" } });
    try std.testing.expectEqualStrings("Why it matters", p.files[0].spots[0].note);
    try std.testing.expectError(error.NotFound, apply(a, p, .{ .remove_spot = .{ .file = 1, .at = 5 } }));
    p = try apply(a, p, .{ .remove_spot = .{ .file = 1, .at = 0 } });
    try std.testing.expectEqual(@as(usize, 0), p.files[0].spots.len);

    p = try apply(a, p, .{ .append_note = .{ .id = 0, .title = "Notes on a.pdf", .text = "> one" } });
    const made = p.notes[0].id;
    p = try apply(a, p, .{ .append_note = .{ .id = made, .title = "", .text = "> two" } });
    try std.testing.expectEqualStrings("> one\n\n> two", p.notes[0].text);
    try std.testing.expectEqualStrings("Notes on a.pdf", p.notes[0].title);
}

test "a library document is read in a project once, by reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = try apply(a, .{ .title = "Invented" }, .{ .add_library = .{ .doc = "ab12", .name = "An Invented Treatise" } });
    p = try apply(a, p, .{ .add_library = .{ .doc = "ab12", .name = "Again" } });
    try std.testing.expectEqual(@as(usize, 1), p.files.len);
    try std.testing.expectEqualStrings("An Invented Treatise.pdf", p.files[0].name);
    try std.testing.expectEqualStrings("ab12", p.files[0].library);
    try std.testing.expectEqual(@as(u64, 0), p.files[0].size);
}
