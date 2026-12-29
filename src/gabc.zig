//! Gregorian chant in Gregorio's gabc, as modern notation in MusicXML (which MuseScore opens), for
//! `dksearch chant2musicxml` (docs/decisions/0133).
//!
//! Each note is a stemless quarter, a punctum with a mora a dotted one; the notes of one syllable are slurred; the
//! divisions become breath, short, single and double bars. The do of a C clef is written as C5 and the fa of an F
//! clef as F4. Rhythm signs other than the mora, liquescence and adiastematic neumes (nabc) are not carried over.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ NotGabc, OutOfMemory };

const heights = "abcdefghijklm";

const Syllable = struct { text: []const u8, new: bool, syllabic: []const u8 = "single" };
const Note = struct { step: u8, octave: i8, alter: i8, long: bool, syllable: usize };
const Event = union(enum) {
    note: Note,
    bar: []const u8,
    /// Words with no note of their own (a verse number, an asterisk), kept for the next syllable.
    words: []const u8,
};

const special = [_][2][]const u8{
    .{ "V/", "℣" }, .{ "R/", "℟" }, .{ "A/", "℣" },  .{ "ae", "æ" }, .{ "oe", "œ" },
    .{ "'ae", "ǽ" }, .{ "'oe", "œ́" }, .{ "+", "†" },
};

fn closing(open: u8) u8 {
    return switch (open) {
        '<' => '>',
        '[' => ']',
        else => 0,
    };
}

/// A syllable's words without gabc's markup, on one line with single spaces.
fn textOf(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var plain: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    scan: while (i < raw.len) {
        const c = raw[i];
        const rest = raw[i..];
        if (std.mem.startsWith(u8, rest, "<sp>")) if (std.mem.indexOf(u8, rest, "</sp>")) |end| {
            const inner = rest[4..end];
            const value = for (special) |s| {
                if (std.mem.eql(u8, s[0], inner)) break s[1];
            } else inner;
            try plain.appendSlice(a, value);
            i += end + 5;
            continue;
        };
        // These hold something that is not sung: the whole element goes.
        inline for (.{ "alt", "nlba", "eu" }) |tag| {
            if (std.mem.startsWith(u8, rest, "<" ++ tag ++ ">")) if (std.mem.indexOf(u8, rest, "</" ++ tag ++ ">")) |end| {
                i += end + tag.len + 3;
                continue :scan;
            };
        }
        if (closing(c) != 0) if (std.mem.indexOfScalar(u8, rest, closing(c))) |end| {
            i += end + 1;
            continue;
        };
        if (c != '{' and c != '}') try plain.append(a, c);
        i += 1;
    }
    var words: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, plain.items, " \t\r\n");
    while (it.next()) |word| {
        if (words.items.len > 0) try words.append(a, ' ');
        try words.appendSlice(a, word);
    }
    return words.items;
}

/// The value of the `name:` header.
pub fn name(head: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, head, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "name")) continue;
        const after = std.mem.trimStart(u8, trimmed["name".len..], " \t");
        if (after.len == 0 or after[0] != ':') continue;
        const end = std.mem.indexOfScalar(u8, after, ';') orelse continue;
        return std.mem.trim(u8, after[1..end], " \t\r");
    }
    return null;
}

const Parsed = struct { title: []const u8, events: []const Event, syllables: []Syllable };

fn parse(a: Allocator, source: []const u8) Error!Parsed {
    const split = std.mem.indexOf(u8, source, "%%") orelse return error.NotGabc;
    // Comments run from % to the end of the line.
    var body: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, source[split + 2 ..], '\n');
    while (lines.next()) |line| {
        try body.appendSlice(a, line[0 .. std.mem.indexOfScalar(u8, line, '%') orelse line.len]);
        try body.append(a, '\n');
    }

    var events: std.ArrayList(Event) = .empty;
    var syllables: std.ArrayList(Syllable) = .empty;
    var clef: u8 = 'c';
    var clef_line: u8 = 'j';
    var flat_key = false;
    var flats: [heights.len]?i8 = @splat(null);

    var text_start: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfAnyPos(u8, body.items, at, "()")) |open| {
        at = open + 1;
        if (body.items[open] == ')') {
            text_start = at;
            continue;
        }
        const close = std.mem.indexOfAnyPos(u8, body.items, at, "()") orelse break;
        if (body.items[close] == '(') {
            text_start = at;
            continue;
        }
        const text = body.items[text_start..open];
        var notes: std.ArrayList(u8) = .empty;
        var inside = body.items[at..close];
        inside = inside[0 .. std.mem.indexOfScalar(u8, inside, '|') orelse inside.len];
        var k: usize = 0;
        while (k < inside.len) : (k += 1) {
            if (inside[k] == '[') if (std.mem.indexOfScalarPos(u8, inside, k, ']')) |end| {
                k = end;
                continue;
            };
            try notes.append(a, inside[k]);
        }
        at = close + 1;
        text_start = at;

        const starts_word = text.len > 0 and std.ascii.isWhitespace(text[0]);
        if (starts_word) flats = @splat(null);
        const words = try textOf(a, text);
        const index = syllables.items.len;
        try syllables.append(a, .{ .text = words, .new = starts_word or events.items.len == 0 });
        var sung = false;

        const n = notes.items;
        var i: usize = 0;
        while (i < n.len) {
            const c = n[i];
            if (c == 'c' or c == 'f') {
                const b: usize = @intFromBool(i + 1 < n.len and n[i + 1] == 'b');
                if (i + 1 + b < n.len and n[i + 1 + b] >= '1' and n[i + 1 + b] <= '4') {
                    clef = c;
                    clef_line = "dfhj"[n[i + 1 + b] - '1'];
                    flat_key = b == 1;
                    flats = @splat(null);
                    i += 2 + b;
                    continue;
                }
            }
            if (std.mem.indexOfScalar(u8, ",`;:", c) != null) {
                const double = c == ':' and i + 1 < n.len and n[i + 1] == ':';
                try events.append(a, .{ .bar = if (double) "light-light" else switch (c) {
                    ';' => "short",
                    ':' => "regular",
                    else => "tick",
                } });
                sung = true;
                flats = @splat(null);
                i += @as(usize, 1) + @intFromBool(double);
                while (i < n.len and (std.ascii.isDigit(n[i]) or n[i] == '_' or n[i] == '\'')) i += 1;
                continue;
            }
            const height = std.mem.indexOfScalar(u8, heights, std.ascii.toLower(c)) orelse {
                i += 1;
                continue;
            };
            const after: u8 = if (i + 1 < n.len) n[i + 1] else 0;
            if (after == 'x' or after == 'y' or after == '#') {
                flats[height] = switch (after) {
                    'x' => -1,
                    '#' => 1,
                    else => 0,
                };
                i += 2;
                continue;
            }
            if (after == '+' or (c == 'z' and after == '0')) {
                i += 2;
                continue;
            }
            // What may follow a note: its shape and rhythm signs, a digit after _ or ' saying where one goes.
            var end = i + 1;
            while (end < n.len) : (end += 1) {
                if (std.mem.indexOfScalar(u8, ".'_~<>wWoOvVsSqrR=", n[end]) != null) continue;
                if (std.ascii.isDigit(n[end]) and (n[end - 1] == '_' or n[end - 1] == '\'')) continue;
                break;
            }
            const mods = n[i + 1 .. end];
            const step: i32 = @as(i32, @intCast(height)) - @as(i32, @intCast(std.mem.indexOfScalar(u8, heights, clef_line).?)) +
                @as(i32, if (clef == 'c') 0 else 3);
            const letter = "CDEFGAB"[@intCast(@mod(step, 7))];
            const octave: i8 = @intCast(@as(i32, if (clef == 'c') 5 else 4) + @divFloor(step, 7));
            const alter: i8 = flats[height] orelse @as(i8, if (flat_key and letter == 'B') -1 else 0);
            var strophes: usize = 0;
            var virgas: usize = 0;
            for (mods) |m| switch (std.ascii.toLower(m)) {
                's' => strophes += 1,
                'v' => virgas += 1,
                else => {},
            };
            const repeats = @min(@max(1, strophes, virgas), 8);
            const mora = std.mem.indexOfScalar(u8, mods, '.') != null;
            for (0..repeats) |r| try events.append(a, .{ .note = .{ .step = letter, .octave = octave, .alter = alter, .long = mora and r == repeats - 1, .syllable = index } });
            sung = true;
            i = end;
        }
        if (!sung and words.len > 0) try events.append(a, .{ .words = words });
    }
    return .{ .title = name(source[0..split]) orelse "Chant", .events = events.items, .syllables = syllables.items };
}

fn escape(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        // XML allows no other control characters.
        0...8, 11, 12, 14...31 => {},
        else => try w.writeByte(c),
    };
}

fn sameSyllable(events: []const Event, i: usize, syllable: usize) bool {
    return switch (events[i]) {
        .note => |n| n.syllable == syllable,
        else => false,
    };
}

/// The chant as a MusicXML score.
pub fn musicXml(a: Allocator, source: []const u8) Error![]const u8 {
    const chant = try parse(a, source);
    // Which part of its word each sung syllable is.
    var sung: std.ArrayList(usize) = .empty;
    for (chant.events) |e| switch (e) {
        .note => |n| if (sung.items.len == 0 or sung.items[sung.items.len - 1] != n.syllable) try sung.append(a, n.syllable),
        else => {},
    };
    for (sung.items, 0..) |s, i| {
        const first = chant.syllables[s].new;
        const last = i + 1 == sung.items.len or chant.syllables[sung.items[i + 1]].new;
        chant.syllables[s].syllabic = if (first and last) "single" else if (first) "begin" else if (last) "end" else "middle";
    }
    var aw: std.Io.Writer.Allocating = .init(a);
    write(a, &aw.writer, chant) catch return error.OutOfMemory;
    return aw.written();
}

fn write(a: Allocator, w: *std.Io.Writer, chant: Parsed) !void {
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<score-partwise version=\"3.1\">\n<work><work-title>");
    try escape(w, chant.title);
    try w.writeAll("</work-title></work>\n<part-list><score-part id=\"P1\"><part-name print-object=\"no\">Voice</part-name></score-part></part-list>\n<part id=\"P1\">\n");
    var measure: std.Io.Writer.Allocating = .init(a);
    var count: usize = 0;
    var carried: []const u8 = "";
    for (chant.events, 0..) |e, i| switch (e) {
        .words => |words| carried = if (carried.len == 0) words else try std.fmt.allocPrint(a, "{s} {s}", .{ carried, words }),
        .bar => |style| try closeMeasure(w, &measure, &count, style),
        .note => |n| {
            const m = &measure.writer;
            const syllable = chant.syllables[n.syllable];
            const before = i > 0 and sameSyllable(chant.events, i - 1, n.syllable);
            const after = i + 1 < chant.events.len and sameSyllable(chant.events, i + 1, n.syllable);
            try m.print("<note><pitch><step>{c}</step>", .{n.step});
            if (n.alter != 0) try m.print("<alter>{d}</alter>", .{n.alter});
            try m.print("<octave>{d}</octave></pitch><duration>{d}</duration><voice>1</voice><type>quarter</type>{s}<stem>none</stem>", .{ n.octave, @as(u8, if (n.long) 3 else 2), if (n.long) "<dot/>" else "" });
            if (before != after) try m.print("<notations><slur type=\"{s}\"/></notations>", .{if (after) "start" else "stop"});
            if (!before and (syllable.text.len > 0 or carried.len > 0)) {
                try m.print("<lyric><syllabic>{s}</syllabic><text>", .{syllable.syllabic});
                try escape(m, carried);
                if (carried.len > 0 and syllable.text.len > 0) try m.writeByte(' ');
                try escape(m, syllable.text);
                try m.writeAll("</text></lyric>");
                carried = "";
            }
            try m.writeAll("</note>\n");
        },
    };
    try closeMeasure(w, &measure, &count, "light-heavy");
    try w.writeAll("</part></score-partwise>\n");
}

fn closeMeasure(w: *std.Io.Writer, measure: *std.Io.Writer.Allocating, count: *usize, style: []const u8) !void {
    if (measure.written().len == 0) return;
    count.* += 1;
    try w.print("<measure number=\"{d}\" implicit=\"yes\">\n", .{count.*});
    if (count.* == 1) try w.writeAll("<attributes><divisions>2</divisions><time print-object=\"no\"><senza-misura/></time>" ++
        "<clef><sign>G</sign><line>2</line></clef></attributes>\n");
    try w.writeAll(measure.written());
    try w.print("<barline location=\"right\"><bar-style>{s}</bar-style></barline></measure>\n", .{style});
    measure.clearRetainingCapacity();
}

const testing = std.testing;

/// The contents of every `<tag>` element, one after another.
fn contents(a: Allocator, xml: []const u8, comptime tag: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitSequence(u8, xml, "<" ++ tag ++ ">");
    _ = it.next();
    while (it.next()) |part| {
        try out.appendSlice(a, part[0..std.mem.indexOf(u8, part, "</" ++ tag ++ ">").?]);
        try out.append(a, '|');
    }
    return out.items;
}

test "chant becomes notes with its words, flats, dots and bars" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const xml = try musicXml(a, "name: Invented;\n%%\n(c4) La(j)tern(hi~) light.(g.) (::) O(ixiv//hi) <sp>V/</sp>() night(gsss) (f3) end(h.) (::)");
    try testing.expectEqualStrings("C|A|B|G|B|A|B|G|G|G|F|", try contents(a, xml, "step"));
    try testing.expectEqualStrings("5|4|4|4|4|4|4|4|4|4|4|", try contents(a, xml, "octave"));
    try testing.expectEqualStrings("-1|-1|", try contents(a, xml, "alter"));
    try testing.expectEqualStrings("La|tern|light.|O|℣ night|end|", try contents(a, xml, "text"));
    try testing.expect(std.mem.startsWith(u8, try contents(a, xml, "syllabic"), "begin|end|single|"));
    try testing.expectEqualStrings("light-light|light-light|", try contents(a, xml, "bar-style"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, xml, "<dot/>"));
    try testing.expectError(error.NotGabc, musicXml(a, "not a chant"));
}

test "damaged chant is read without failing" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{ "%%", "%%(", "%%)((", "%%a(c", "%%<sp>(f)", "%%x(cb)(c9)(zzzz)([)", "%%{<(g_9'0v)" }) |bad|
        _ = try musicXml(ar.allocator(), bad);
}
