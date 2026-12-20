//! California's codes and constitution, from the Legislative Counsel's database files
//! (`pubinfo_YYYY.zip`, https://downloads.leginfo.legislature.ca.gov/; docs/decisions/0095). One document for each
//! version of a section. The tables are tab-separated with text in backticks; a section's words are a separate XML
//! part of the same archive.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const api = @import("../../connector.zig");
const doc = @import("../../document.zig");
const htmltext = @import("../../htmltext.zig");
const ziparchive = @import("../../ziparchive.zig");
const citations = @import("../../citations.zig");
const cap = @import("cap.zig");

const max_entries = 1_000_000;
const max_table_bytes = 512 * 1024 * 1024;
const checkpoint_every = 500;

pub const Error = error{ OutOfMemory, Missing, BadFiles, SourceFailed };

pub const Options = struct {
    /// A `pubinfo_YYYY.zip`, or a folder of them: the newest session is read, which holds the law as it stands.
    root: []const u8,
    max_text: usize,
};

/// Takes one document. False: stop.
pub const Submit = struct {
    ptr: *anyopaque,
    document: *const fn (*anyopaque, Allocator, doc.Document) Allocator.Error!bool,
};

pub const Result = struct { interrupted: bool = false };

const Table = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    /// The next row with `n` fields, `NULL` and the backticks taken off. Null at the end; rows of another width are
    /// counted in `bad`.
    fn next(self: *Table, comptime n: usize, bad: *usize) ?[n][]const u8 {
        rows: while (self.lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            var out: [n][]const u8 = undefined;
            var it = std.mem.splitScalar(u8, line, '\t');
            for (&out) |*f| {
                const s = it.next() orelse {
                    bad.* += 1;
                    continue :rows;
                };
                f.* = if (std.mem.eql(u8, s, "NULL")) "" else if (s.len >= 2 and s[0] == '`' and s[s.len - 1] == '`') s[1 .. s.len - 1] else s;
            }
            if (it.next() != null) {
                bad.* += 1;
                continue;
            }
            return out;
        }
        return null;
    }
};

fn table(text: []const u8) Table {
    return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
}

/// The newest `pubinfo_YYYY.zip` in the folder.
fn newest(io: Io, arena: Allocator, root: []const u8) Error![]const u8 {
    const st = Io.Dir.cwd().statFile(io, root, .{}) catch return error.Missing;
    if (st.kind != .directory) return root;
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return error.Missing;
    defer dir.close(io);
    var best: []const u8 = "";
    var it = dir.iterate();
    while (it.next(io) catch return error.SourceFailed) |e| {
        if (e.kind != .file or !isSessionFile(e.name)) continue;
        if (std.mem.lessThan(u8, best, e.name)) best = try arena.dupe(u8, e.name);
    }
    if (best.len == 0) return error.Missing;
    return std.fs.path.join(arena, &.{ root, best });
}

pub fn isSessionFile(name: []const u8) bool {
    if (name.len != "pubinfo_2027.zip".len or !std.mem.startsWith(u8, name, "pubinfo_") or !std.mem.endsWith(u8, name, ".zip")) return false;
    for (name[8..12]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// The position key of the outline: the code and its division, title, part, chapter and article.
fn outlineKey(arena: Allocator, code: []const u8, levels: [5][]const u8, depth: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, code);
    for (levels, 0..) |l, i| {
        try out.append(arena, '\t');
        if (i <= depth) try out.appendSlice(arena, l);
    }
    return out.items;
}

/// The words of a section's XML. A fraction's parts would otherwise run together.
fn plain(arena: Allocator, xml: []const u8) Allocator.Error![]const u8 {
    const marked = try std.mem.replaceOwned(u8, arena, xml, "</caml:Numerator>", "</caml:Numerator>/");
    return std.mem.trim(u8, try htmltext.toText(arena, marked), " \r\n\t");
}

pub fn run(gpa: Allocator, io: Io, o: Options, submit: Submit, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8, checkpoint: *std.ArrayList(u8)) Error!Result {
    var keep_state = std.heap.ArenaAllocator.init(gpa);
    defer keep_state.deinit();
    const keep = keep_state.allocator();

    const path = try newest(io, keep, o.root);
    const file_name = std.fs.path.basename(path);
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return error.Missing;
    defer file.close(io);
    var archive: ziparchive.Archive = undefined;
    archive.openWith(keep, io, file, max_entries) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFiles;

    var parts: std.StringHashMapUnmanaged(usize) = .empty;
    for (archive.entries, 0..) |e, i| try parts.put(keep, e.name, i);
    const whole = struct {
        fn read(a: *ziparchive.Archive, map: *const std.StringHashMapUnmanaged(usize), arena: Allocator, name: []const u8) Error![]const u8 {
            const i = map.get(name) orelse return error.BadFiles;
            return a.readEntry(arena, a.entries[i], max_table_bytes) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else error.BadFiles;
        }
    }.read;

    var bad: usize = 0;
    var codes: std.StringHashMapUnmanaged([]const u8) = .empty;
    var t = table(try whole(&archive, &parts, keep, "CODES_TBL.dat"));
    while (t.next(2, &bad)) |r| {
        // "Penal Code - PEN"
        const end = std.mem.lastIndexOf(u8, r[1], " - ") orelse r[1].len;
        try codes.put(keep, r[0], r[1][0..end]);
    }
    var outline: std.StringHashMapUnmanaged([]const u8) = .empty;
    t = table(try whole(&archive, &parts, keep, "LAW_TOC_TBL.dat"));
    while (t.next(19, &bad)) |r| {
        const levels = [5][]const u8{ r[1], r[2], r[3], r[4], r[5] };
        try outline.put(keep, try outlineKey(keep, r[0], levels, 4), std.mem.trim(u8, r[6], " "));
    }

    const sections = try whole(&archive, &parts, keep, "LAW_SECTION_TBL.dat");
    // How many versions each section has, so that only those with several are told apart in name and identifier.
    var versions: std.StringHashMapUnmanaged(u32) = .empty;
    var total: usize = 0;
    t = table(sections);
    while (t.next(18, &bad)) |r| {
        const got = try versions.getOrPut(keep, try std.fmt.allocPrint(keep, "{s}\t{s}\t{s}", .{ r[1], r[2], if (std.mem.eql(u8, r[1], "CONS")) r[12] else "" }));
        got.value_ptr.* = if (got.found_existing) got.value_ptr.* + 1 else 1;
        total += 1;
    }
    for (0..bad) |_| control.rejectAt(.unreadable, "a table row");

    var done: usize = 0;
    if (resume_from) |p| if (std.mem.lastIndexOfScalar(u8, p, ':')) |colon| if (std.mem.eql(u8, p[0..colon], file_name)) {
        done = std.fmt.parseInt(usize, p[colon + 1 ..], 10) catch 0;
    };

    var item_state = std.heap.ArenaAllocator.init(gpa);
    defer item_state.deinit();
    var row: usize = 0;
    var unused: usize = 0;
    t = table(sections);
    while (t.next(18, &unused)) |r| : (row += 1) {
        if (row < done) continue;
        if (control.isCancelled()) {
            try checkpoint.print(gpa, "{s}:{d}", .{ file_name, row });
            return .{ .interrupted = true };
        }
        if (row % checkpoint_every == 0) {
            control.setProgress(row, total);
            var buf: [96]u8 = undefined;
            if (row > done) sink.checkpoint(std.fmt.bufPrint(&buf, "{s}:{d}", .{ file_name, row }) catch unreachable) catch |e| switch (e) {
                error.Stopped => return .{ .interrupted = true },
                else => return error.SourceFailed,
            };
        }
        if (!std.mem.eql(u8, r[15], "Y")) continue;
        _ = item_state.reset(.retain_capacity);
        const a = item_state.allocator();
        const code = r[1];
        const number = std.mem.trimEnd(u8, r[2], ".");
        const part = parts.get(r[14]) orelse {
            control.rejectAt(.unreadable, r[0]);
            continue;
        };
        const xml = archive.readEntry(a, archive.entries[part], o.max_text) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => {
                control.rejectAt(.too_large, r[0]);
                continue;
            },
            else => {
                control.rejectAt(.unreadable, r[0]);
                continue;
            },
        };
        const body = try plain(a, xml);
        if (body.len == 0) {
            control.rejectAt(.no_text, r[0]);
            continue;
        }

        const constitution = std.mem.eql(u8, code, "CONS");
        const article = r[12];
        const code_name = codes.get(code) orelse code;
        // "SEC. 5" in the constitution, a bare number in the codes.
        const bare = if (constitution and std.ascii.startsWithIgnoreCase(number, "SEC. ")) number[5..] else number;
        const cite = if (constitution)
            try std.fmt.allocPrint(a, "Cal. Const., art. {s}, § {s}", .{ article, bare })
        else
            try std.fmt.allocPrint(a, "Cal. {s} § {s}", .{ code_name, bare });
        const several = (versions.get(try std.fmt.allocPrint(a, "{s}\t{s}\t{s}", .{ code, r[2], if (constitution) article else "" })) orelse 1) > 1;
        const added = if (r[3].len > 0) try std.fmt.allocPrint(a, "Stats. {s}, Ch. {s}{s}{s}", .{ r[3], r[4], if (r[5].len > 0) ", Sec. " else "", r[5] }) else "";
        const title = if (several) try std.fmt.allocPrint(a, "{s} (version of {s})", .{ cite, if (added.len > 0) added else r[0] }) else cite;
        var id = if (constitution)
            try std.fmt.allocPrint(a, "ca:CONS:{s}:{s}", .{ article, bare })
        else
            try std.fmt.allocPrint(a, "ca:{s}:{s}", .{ code, bare });
        // The row's own identifier tells versions apart and does not depend on the order of the rows.
        if (several) id = try std.fmt.allocPrint(a, "{s}:{s}", .{ id, r[0] });

        const levels = [5][]const u8{ r[8], r[9], r[10], r[11], r[12] };
        var crumbs: std.ArrayList(u8) = .empty;
        try crumbs.appendSlice(a, if (constitution) "California Constitution" else code_name);
        for (levels, 0..) |l, depth| {
            if (l.len == 0) continue;
            const heading = outline.get(try outlineKey(a, code, levels, depth)) orelse continue;
            if (heading.len > 0) try crumbs.print(a, " > {s}", .{heading});
        }
        var text: std.ArrayList(u8) = .empty;
        try text.print(a, "{s}\n\n{s}\n\n{s}", .{ title, crumbs.items, body });
        const history = std.mem.trim(u8, r[13], " ");
        if (history.len > 0) try text.print(a, "\n\nHistory: {s}", .{history});

        var url: std.ArrayList(u8) = .empty;
        try url.print(a, "https://leginfo.legislature.ca.gov/faces/codes_displaySection.xhtml?lawCode={s}&sectionNum=", .{code});
        try escape(a, &url, r[2]);
        if (constitution) {
            try url.appendSlice(a, "&article=");
            try escape(a, &url, article);
        }

        var extra: std.ArrayList(doc.Extra) = .empty;
        const effective = if (r[6].len >= 10) r[6][0..10] else "";
        const fields = [_]doc.Extra{
            .{ .key = "domain_limit", .value = "none" },
            .{ .key = "jurisdiction", .value = "California" },
            .{ .key = "cite", .value = cite },
            .{ .key = "section", .value = bare },
            .{ .key = "law", .value = if (constitution) "California Constitution" else code_name },
            .{ .key = "status", .value = "current" },
            .{ .key = "effective", .value = effective },
        };
        for (fields) |f| if (f.value.len > 0) try extra.append(a, f);
        var cited: citations.Found = .{ .arena = a };
        try cited.scan(body);
        try cited.appendTo(&extra);

        const d: doc.Document = .{
            .connector = "",
            .source_id = id,
            .source_dataset = "California Codes",
            .dataset_version = file_name,
            .canonical_url = url.items,
            .title = title,
            .text = text.items,
            .content_type = "text/plain",
            .modified_at = cap.decisionTime(effective),
            .extra = extra.items,
        };
        if (!try submit.document(submit.ptr, a, d)) {
            try checkpoint.print(gpa, "{s}:{d}", .{ file_name, row });
            return .{ .interrupted = true };
        }
    }
    control.setProgress(total, total);
    return .{};
}

fn escape(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    for (s) |c| if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-') try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
}

const testing = std.testing;

const Got = struct {
    arena: Allocator,
    docs: std.ArrayList(doc.Document) = .empty,
    stop_after: usize = 1000,

    fn take(ptr: *anyopaque, _: Allocator, d: doc.Document) Allocator.Error!bool {
        const self: *Got = @ptrCast(@alignCast(ptr));
        if (self.docs.items.len >= self.stop_after) return false;
        try self.docs.append(self.arena, try d.clone(self.arena));
        return true;
    }
};

fn extraOf(d: doc.Document, key: []const u8) []const u8 {
    for (d.extra) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
    return "";
}

const NoSink = struct {
    fn submit(_: *anyopaque, _: doc.Document) api.Sink.Error!void {}
    fn checkpoint(_: *anyopaque, _: []const u8) api.Sink.Error!void {}
    var state: u8 = 0;
    const sink: api.Sink = .{ .ptr = &state, .vtable = &.{ .submit = submit, .checkpoint = checkpoint } };
};

test "sections of the codes and the constitution, their place, and a run taken up again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pubinfo_2027.zip", .data = @embedFile("../../testdata/dump/pubinfo_2027.zip") });
    // An older session is left alone.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pubinfo_2025.zip", .data = "not read" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var control: api.Control = .{};
    var mark: std.ArrayList(u8) = .empty;
    defer mark.deinit(testing.allocator);
    var got: Got = .{ .arena = a };
    const r = try run(testing.allocator, testing.io, .{ .root = root, .max_text = 1 << 20 }, .{ .ptr = &got, .document = Got.take }, NoSink.sink, &control, null, &mark);
    try testing.expect(!r.interrupted);
    const d = got.docs.items;
    try testing.expectEqual(@as(usize, 4), d.len);
    try testing.expectEqualStrings("ca:PEN:187", d[0].source_id);
    try testing.expectEqualStrings("Cal. Penal Code § 187", d[0].title.?);
    try testing.expect(std.mem.indexOf(u8, d[0].text.?, "Penal Code > TITLE 8. OF CRIMES AGAINST THE PERSON > PART 1. Homicide\n") != null);
    try testing.expect(std.mem.indexOf(u8, d[0].text.?, "History: Amended by") != null);
    try testing.expectEqualStrings("18 U.S.C. § 1111", extraOf(d[0], "cites"));
    try testing.expectEqualStrings("https://leginfo.legislature.ca.gov/faces/codes_displaySection.xhtml?lawCode=PEN&sectionNum=187.", d[0].canonical_url.?);
    // Two versions of one section are two documents.
    try testing.expectEqualStrings("ca:PEN:9:PEN9a", d[1].source_id);
    try testing.expectEqualStrings("Cal. Penal Code § 9 (version of Stats. 2023, Ch. 1, Sec. 2)", d[2].title.?);
    try testing.expect(std.mem.indexOf(u8, d[1].text.?, "1/2") != null);
    try testing.expectEqualStrings("Cal. Const., art. XIII B, § 5", d[3].title.?);

    var first: Got = .{ .arena = a, .stop_after = 2 };
    const stopped = try run(testing.allocator, testing.io, .{ .root = root, .max_text = 1 << 20 }, .{ .ptr = &first, .document = Got.take }, NoSink.sink, &control, null, &mark);
    try testing.expect(stopped.interrupted);
    try testing.expectEqualStrings("pubinfo_2027.zip:2", mark.items);
    var rest: Got = .{ .arena = a };
    var mark2: std.ArrayList(u8) = .empty;
    defer mark2.deinit(testing.allocator);
    _ = try run(testing.allocator, testing.io, .{ .root = root, .max_text = 1 << 20 }, .{ .ptr = &rest, .document = Got.take }, NoSink.sink, &control, mark.items, &mark2);
    try testing.expectEqual(@as(usize, 2), rest.docs.items.len);
}
