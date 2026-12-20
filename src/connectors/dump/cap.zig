//! One case of the Caselaw Access Project (docs/decisions/0084): the JSON of a case, as found under `json/` in a
//! volume ZIP, to a document. Pure: no I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const doc = @import("../../document.zig");
const citations = @import("../../citations.zig");

pub const Error = error{ OutOfMemory, BadCase, NoText };

/// Where a volume lies in the layout of static.case.law: `REPORTER/VOLUME.zip`.
pub const Volume = struct { reporter: []const u8, number: []const u8 };

/// The reporter and volume named by the path of a volume ZIP, or null when the path does not name both.
pub fn volumeOf(path: []const u8) ?Volume {
    const dir = std.fs.path.dirname(path) orelse return null;
    const reporter = std.fs.path.basename(dir);
    const number = std.fs.path.stem(std.fs.path.basename(path));
    if (reporter.len == 0 or number.len == 0 or std.mem.eql(u8, reporter, ".") or std.mem.eql(u8, reporter, "..")) return null;
    for ([_][]const u8{ reporter, number }) |part| for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    return .{ .reporter = reporter, .number = number };
}

fn text(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return switch (v) {
        .string => |s| std.mem.trim(u8, s, " \t\r\n"),
        else => "",
    };
}

fn object(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn list(obj: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const v = obj.get(key) orelse return &.{};
    return switch (v) {
        .array => |x| x.items,
        else => &.{},
    };
}

/// `1847`, `1847-01` or `1847-01-15` as seconds since 1970 (negative before it); the first day of what is named.
pub fn decisionTime(s: []const u8) ?i64 {
    var it = std.mem.splitScalar(u8, s, '-');
    const ys = it.next() orelse return null;
    if (ys.len != 4) return null;
    const year = std.fmt.parseInt(u14, ys, 10) catch return null;
    if (year < 1000) return null;
    var month: i64 = 1;
    var day: i64 = 1;
    if (it.next()) |m| {
        month = std.fmt.parseInt(u4, m, 10) catch return null;
        if (it.next()) |d| day = std.fmt.parseInt(u5, d, 10) catch return null;
    }
    if (it.next() != null or month < 1 or month > 12 or day < 1 or day > 31) return null;
    // Days from the civil date (Howard Hinnant's algorithm).
    const y: i64 = if (month <= 2) @as(i64, year) - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return (era * 146097 + doe - 719468) * 86400;
}

fn opinionHeading(kind: []const u8) []const u8 {
    const names = [_]struct { []const u8, []const u8 }{
        .{ "majority", "Majority opinion" },
        .{ "dissent", "Dissent" },
        .{ "concurrence", "Concurrence" },
        .{ "concurring-in-part-and-dissenting-in-part", "Concurring in part and dissenting in part" },
        .{ "rehearing", "Rehearing" },
    };
    for (names) |n| if (std.mem.eql(u8, kind, n[0])) return n[1];
    return "Opinion";
}

/// Appends each line of `body` as a paragraph of its own.
fn paragraphs(a: Allocator, out: *std.ArrayList(u8), body: []const u8) Allocator.Error!void {
    var it = std.mem.tokenizeScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        try out.appendSlice(a, line);
        try out.appendSlice(a, "\n\n");
    }
}

/// The document of one case. `file` is the JSON's name without folder and extension (`0001-01`). Everything is
/// allocated in `a`, which should be an arena.
pub fn parse(a: Allocator, json: []const u8, volume: ?Volume, file: []const u8) Error!doc.Document {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadCase;
    const case = switch (root) {
        .object => |o| o,
        else => return error.BadCase,
    };
    const id = switch (case.get("id") orelse return error.BadCase) {
        .integer => |n| n,
        else => return error.BadCase,
    };
    const name = text(case, "name");
    const short = if (text(case, "name_abbreviation").len > 0) text(case, "name_abbreviation") else name;
    const date = text(case, "decision_date");
    const docket = text(case, "docket_number");
    const court = if (object(case, "court")) |c| text(c, "name") else "";
    const jurisdiction = if (object(case, "jurisdiction")) |j| (if (text(j, "name_long").len > 0) text(j, "name_long") else text(j, "name")) else "";

    var extra: std.ArrayList(doc.Extra) = .empty;
    try extra.append(a, .{ .key = "domain_limit", .value = "none" });
    var cites: std.ArrayList([]const u8) = .empty;
    var official: []const u8 = "";
    for (list(case, "citations")) |c| {
        const o = switch (c) {
            .object => |o| o,
            else => continue,
        };
        const cite = text(o, "cite");
        if (cite.len == 0) continue;
        try cites.append(a, cite);
        try extra.append(a, .{ .key = "cite", .value = cite });
        if (official.len == 0 or std.mem.eql(u8, text(o, "type"), "official")) official = cite;
    }
    const fields = [_]struct { []const u8, []const u8 }{
        .{ "court", court },
        .{ "jurisdiction", jurisdiction },
        .{ "docket", docket },
        .{ "decision_date", date },
        .{ "reporter", if (volume) |v| v.reporter else "" },
        .{ "volume", if (volume) |v| v.number else "" },
    };
    for (fields) |f| if (f[1].len > 0) try extra.append(a, .{ .key = f[0], .value = f[1] });

    // What the case cites, as CAP lists it.
    var cited: citations.Found = .{ .arena = a };
    for (list(case, "cites_to")) |c| switch (c) {
        .object => |o| try cited.add(text(o, "cite")),
        else => {},
    };
    try cited.appendTo(&extra);

    var out: std.ArrayList(u8) = .empty;
    try paragraphs(a, &out, name);
    for (cites.items) |c| try paragraphs(a, &out, c);
    try paragraphs(a, &out, court);
    if (date.len > 0) try out.print(a, "Decided {s}\n\n", .{date});
    if (docket.len > 0) try out.print(a, "Docket {s}\n\n", .{docket});
    const header_end = out.items.len;
    var author: ?[]const u8 = null;
    if (object(case, "casebody")) |body| {
        try paragraphs(a, &out, text(body, "head_matter"));
        for (list(body, "opinions")) |op| {
            const o = switch (op) {
                .object => |o| o,
                else => continue,
            };
            const words = text(o, "text");
            if (words.len == 0) continue;
            const kind = text(o, "type");
            const by = text(o, "author");
            try out.print(a, "## {s}", .{opinionHeading(kind)});
            if (by.len > 0) {
                var line = std.mem.tokenizeAny(u8, by, "\r\n");
                try out.print(a, ", {s}", .{line.next() orelse ""});
                if (author == null and std.mem.eql(u8, kind, "majority")) author = by;
            }
            try out.appendSlice(a, "\n\n");
            try paragraphs(a, &out, words);
        }
    }
    if (out.items.len == header_end) return error.NoText;

    const year: []const u8 = if (decisionTime(date) != null) date[0..4] else "";
    var title: std.ArrayList(u8) = .empty;
    try title.appendSlice(a, short);
    if (official.len > 0) try title.print(a, "{s}{s}", .{ if (title.items.len > 0) ", " else "", official });
    if (year.len > 0) try title.print(a, " ({s})", .{year});

    return .{
        .connector = "",
        .source_id = try std.fmt.allocPrint(a, "cap:{d}", .{id}),
        .source_dataset = "Caselaw Access Project",
        .canonical_url = if (volume) |v| try std.fmt.allocPrint(a, "https://static.case.law/{s}/{s}/html/{s}.html", .{ v.reporter, v.number, file }) else null,
        .title = if (title.items.len > 0) title.items else null,
        .text = std.mem.trimEnd(u8, out.items, "\n"),
        .author = author,
        .content_type = "text/plain",
        .published_at = decisionTime(date),
        .extra = extra.items,
    };
}

const testing = std.testing;

test "a case becomes a document with its citation, court, date and opinions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"id": 7, "name": "Harbour Board v. Lantern Company", "name_abbreviation": "Harbour Bd. v. Lantern Co.",
        \\ "decision_date": "1847-03", "docket_number": "No. 12",
        \\ "citations": [{"type": "parallel", "cite": "9 N.W. 9"}, {"type": "official", "cite": "1 Test 5"}],
        \\ "cites_to": [{"cite": "2 Mich. 3"}, {"cite": "1 Test 5"}],
        \\ "court": {"name": "Test Supreme Court"}, "jurisdiction": {"name": "Test.", "name_long": "Testland"},
        \\ "casebody": {"head_matter": "A lamp must be kept lit.", "opinions": [
        \\   {"type": "majority", "author": "Reed, J.", "text": "The lamp went out.\nThe company pays."},
        \\   {"type": "dissent", "author": "", "text": "The wind did it."}]}}
    ;
    const d = try parse(a, json, volumeOf("/data/cap/mich/3.zip"), "0005-01");
    try testing.expectEqualStrings("cap:7", d.source_id);
    try testing.expectEqualStrings("Harbour Bd. v. Lantern Co., 1 Test 5 (1847)", d.title.?);
    try testing.expectEqualStrings("https://static.case.law/mich/3/html/0005-01.html", d.canonical_url.?);
    try testing.expectEqualStrings("Reed, J.", d.author.?);
    try testing.expectEqual(decisionTime("1847-03-01").?, d.published_at.?);
    try testing.expect(std.mem.indexOf(u8, d.text.?, "## Majority opinion, Reed, J.\n\nThe lamp went out.\n\nThe company pays.\n\n## Dissent\n\nThe wind did it.") != null);
    try testing.expect(std.mem.indexOf(u8, d.text.?, "9 N.W. 9") != null);

    try testing.expectError(error.BadCase, parse(a, "[1]", null, "x"));
    try testing.expectError(error.BadCase, parse(a, "{\"name\": \"no id\"}", null, "x"));
    try testing.expectError(error.NoText, parse(a, "{\"id\": 1, \"name\": \"Empty\"}", null, "x"));
}

test "decision dates, also before 1970, and volume names" {
    try testing.expectEqual(@as(?i64, 0), decisionTime("1970-01-01"));
    try testing.expectEqual(@as(?i64, -86400), decisionTime("1969-12-31"));
    for ([_][]const u8{ "", "47", "1847-13", "1847-01-32", "1847-1-1-1", "soon" }) |bad| try testing.expectEqual(@as(?i64, null), decisionTime(bad));
    try testing.expect(volumeOf("1.zip") == null);
    try testing.expectEqualStrings("f-supp-2d", volumeOf("x/f-supp-2d/10.zip").?.reporter);
}
