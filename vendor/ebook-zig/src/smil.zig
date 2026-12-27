// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! SMIL, as books use it to synchronize audio with text, in three dialects:
//! - SMIL 1.0 as profiled by DAISY 2.02 (no namespace; `clip-begin`);
//! - the SMIL 2.0 profile of DAISY 3 (ANSI/NISO Z39.86-2005 §7);
//! - EPUB 3.3 media overlay documents (§9), SMIL 3.0.
//!
//! The result is the `par`s in playback order. The `seq`s around them are kept
//! as `containers`, which carry what a player needs to skip or escape a
//! structure. Timing beyond that order (`endsync`, `dur`, `end` events) is
//! recorded, not interpreted.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;
const xmldoc = @import("xmldoc.zig");

pub const Meta = struct {
    name: []const u8,
    content: []const u8,
};

/// An `audio` element. Times are microseconds from the start of `src`.
pub const Clip = struct {
    id: []const u8,
    src: []const u8,
    /// Null when absent or not a clock value this parser reads.
    begin_us: ?u64,
    end_us: ?u64,
    /// A begin or end was written but is not a clock value this parser reads
    /// (so `begin_us` or `end_us` is null although the book gave one).
    malformed: bool = false,

    /// Length of the clip, if both ends are known and ordered.
    pub fn durationUs(c: Clip) ?u64 {
        const b = c.begin_us orelse return null;
        const e = c.end_us orelse return null;
        return if (e >= b) e - b else null;
    }
};

pub const Dialect = enum { smil1, daisy3, overlay };

pub const smil20_namespace = "http://www.w3.org/2001/SMIL20/";
pub const smil30_namespace = "http://www.w3.org/ns/SMIL";
const ops_namespace = "http://www.idpf.org/2007/ops";

/// A `seq`. Absent attributes are "".
pub const Container = struct {
    /// Index into `Smil.containers`.
    parent: ?u32,
    id: []const u8,
    class: []const u8,
    /// `epub:type` (media overlays).
    type: []const u8,
    /// `customTest` (DAISY 3): the id of a `CustomTest`.
    custom_test: []const u8,
    /// `epub:textref` (media overlays): what the whole sequence reads.
    textref: []const u8,
    /// `end`, which marks escapable structures and pauses in DAISY 3.
    end: []const u8,

    /// What `end` says (§7.8); nothing, if it is not one of the allowed values.
    pub fn endValues(c: Container) EndValues {
        return parseEnd(c.end);
    }
};

/// The `end` of a `seq` in DAISY 3 (Z39.86-2005 §7.8.1):
/// `DTBuserEscape;childId.end`, `DTBuserResume(;childId.end + clock)?` or both.
pub const EndValues = struct {
    /// The structure can be escaped by the reader.
    escapable: bool = false,
    /// A producer pause: playback stops at the end of the structure until the
    /// reader resumes.
    pause: bool = false,
    /// The id of the last child of the `seq`, which the pause follows; "" for
    /// none.
    child: []const u8 = "",
    /// How long a producer pause lasts, if it is timed.
    pause_us: ?u64 = null,
};

/// Reads an `end` attribute as §7.8.1 allows it. A value that is not one of
/// those gives no escape and no pause. The result points into `text`.
pub fn parseEnd(text: []const u8) EndValues {
    var out: EndValues = .{};
    var items = mem.splitScalar(u8, text, ';');
    var count: usize = 0;
    while (items.next()) |raw| {
        const item = mem.trim(u8, raw, " \t\r\n");
        count += 1;
        if (count > 3) return .{};
        if (mem.eql(u8, item, "DTBuserEscape")) {
            if (out.escapable) return .{};
            out.escapable = true;
        } else if (mem.eql(u8, item, "DTBuserResume")) {
            if (out.pause) return .{};
            out.pause = true;
        } else if (mem.indexOf(u8, item, ".end")) |dot| {
            // `childId.end` or `childId.end + clock`, after an escape or a resume.
            if ((!out.pause and !out.escapable) or out.child.len != 0 or dot == 0) return .{};
            out.child = mem.trim(u8, item[0..dot], " \t");
            const rest = mem.trim(u8, item[dot + ".end".len ..], " \t");
            if (rest.len != 0) {
                if (rest[0] != '+') return .{};
                out.pause_us = parseClock(mem.trim(u8, rest[1..], " \t")) orelse return .{};
            }
        } else return .{};
    }
    return out;
}

/// A DAISY 3 `customTest`: a kind of structure the reader can turn off.
pub const CustomTest = struct {
    id: []const u8,
    /// Whether it is played unless the reader says otherwise.
    default_state: bool,
};

pub const Par = struct {
    /// The `seq` this is directly in.
    container: ?u32,
    /// `epub:type` (media overlays); "".
    type: []const u8,
    /// `customTest` (DAISY 3); "".
    custom_test: []const u8,
    /// `href` of an `a` around the par or its media (DAISY); "".
    link: []const u8,
    /// `img@src` (DAISY 3); "".
    image_src: []const u8,
    id: []const u8,
    class: []const u8,
    /// `system-required` as written, e.g. `pagenumber-on` (the page-number
    /// toggle of DAISY 2.02); "" if absent.
    system_required: []const u8,
    /// `text@src` ("ncc.html#id"); "" if the par has no text.
    text_src: []const u8,
    text_id: []const u8,
    clips: []const Clip,
};

/// A `ref` of a master SMIL: one per SMIL file of the book, in reading order.
pub const Ref = struct {
    id: []const u8,
    title: []const u8,
    src: []const u8,
};

pub const Smil = struct {
    arena: std.heap.ArenaAllocator,
    dialect: Dialect,
    containers: []const Container,
    custom_tests: []const CustomTest,
    meta: []const Meta,
    /// `dur` of the body's first `seq`, when it is a clock value.
    duration_us: ?u64,
    pars: []const Par,
    refs: []const Ref,
    ignored_elements: u32,

    pub fn deinit(s: *Smil) void {
        s.arena.deinit();
        s.* = undefined;
    }

    pub fn metaValue(s: *const Smil, name: []const u8) ?[]const u8 {
        for (s.meta) |m| if (mem.eql(u8, m.name, name)) return m.content;
        return null;
    }

    /// Sum of the lengths of all clips with known length.
    pub fn audioDurationUs(s: *const Smil) u64 {
        var total: u64 = 0;
        for (s.pars) |p| for (p.clips) |c| {
            total +|= c.durationUs() orelse 0;
        };
        return total;
    }
};

pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Smil {
    var doc = try xmldoc.parse(gpa, bytes, path, limits, diag);
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const root = doc.root;
    const dialect: ?Dialect = if (root.name.uri.len == 0)
        .smil1
    else if (mem.startsWith(u8, root.name.uri, smil20_namespace))
        .daisy3
    else if (mem.eql(u8, root.name.uri, smil30_namespace))
        .overlay
    else
        null;
    if (dialect == null or !mem.eql(u8, root.name.local, "smil")) {
        Diagnostic.report(diag, .daisy_smil_invalid, path, null);
        Diagnostic.locate(diag, 0, 0, "root element is not smil");
        return error.InvalidPublication;
    }
    var w: Walker = .{ .a = a, .dialect = dialect.? };
    var meta: std.ArrayList(Meta) = .empty;
    var custom_tests: std.ArrayList(CustomTest) = .empty;
    var duration: ?u64 = null;

    var top = root.elements();
    while (top.next()) |section| {
        if (mem.eql(u8, section.name.local, "head")) {
            var it = section.elements();
            while (it.next()) |el| {
                const n = el.name.local;
                if (mem.eql(u8, n, "meta")) {
                    try meta.append(a, .{ .name = try w.attr(el, "name"), .content = try w.attr(el, "content") });
                } else if (mem.eql(u8, n, "customAttributes")) {
                    var tests = el.elements();
                    while (tests.next()) |t| try custom_tests.append(a, .{
                        .id = try w.attr(t, "id"),
                        .default_state = mem.eql(u8, t.attr("defaultState") orelse "", "true"),
                    });
                } else if (!mem.eql(u8, n, "layout") and !mem.eql(u8, n, "metadata")) w.ignored += 1;
            }
        } else if (mem.eql(u8, section.name.local, "body")) {
            var it = section.elements();
            while (it.next()) |el| if (mem.eql(u8, el.name.local, "seq")) {
                if (el.attr("dur")) |d| duration = parseClock(d);
                break;
            };
            // An overlay's body may itself name what it reads.
            const textref = section.attrNs(ops_namespace, "textref");
            try w.walk(section, if (textref != null) try w.container(section, null) else null, "");
        }
    }
    return .{
        .arena = arena,
        .dialect = dialect.?,
        .containers = w.containers.items,
        .custom_tests = custom_tests.items,
        .meta = meta.items,
        .duration_us = duration,
        .pars = w.pars.items,
        .refs = w.refs.items,
        .ignored_elements = w.ignored,
    };
}

/// Recursion is bounded by `Limits.max_xml_depth`.
const Walker = struct {
    a: mem.Allocator,
    dialect: Dialect,
    containers: std.ArrayList(Container) = .empty,
    pars: std.ArrayList(Par) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    ignored: u32 = 0,

    const OOM = mem.Allocator.Error;

    fn attr(w: *Walker, el: *const xmldoc.Element, name: []const u8) OOM![]const u8 {
        return w.a.dupe(u8, el.attr(name) orelse "");
    }

    fn opsAttr(w: *Walker, el: *const xmldoc.Element, name: []const u8) OOM![]const u8 {
        return w.a.dupe(u8, el.attrNs(ops_namespace, name) orelse "");
    }

    fn container(w: *Walker, el: *const xmldoc.Element, parent: ?u32) OOM!u32 {
        try w.containers.append(w.a, .{
            .parent = parent,
            .id = try w.attr(el, "id"),
            .class = try w.attr(el, "class"),
            .type = try w.opsAttr(el, "type"),
            .custom_test = try w.attr(el, "customTest"),
            .textref = try w.opsAttr(el, "textref"),
            .end = try w.attr(el, "end"),
        });
        return @intCast(w.containers.items.len - 1);
    }

    fn walk(w: *Walker, el: *const xmldoc.Element, inside: ?u32, link: []const u8) OOM!void {
        var it = el.elements();
        while (it.next()) |child| {
            const n = child.name.local;
            if (mem.eql(u8, n, "seq")) {
                try w.walk(child, try w.container(child, inside), link);
            } else if (mem.eql(u8, n, "par")) {
                try w.addPar(child, inside, link);
            } else if (mem.eql(u8, n, "a")) {
                try w.walk(child, inside, try w.attr(child, "href"));
            } else if (mem.eql(u8, n, "ref")) {
                try w.refs.append(w.a, .{ .id = try w.attr(child, "id"), .title = try w.attr(child, "title"), .src = try w.attr(child, "src") });
            } else if (w.dialect == .daisy3 and isMedia(n)) {
                // DAISY 3 allows a media object on its own in a sequence.
                var par = try w.newPar(child, inside, link);
                var clips: std.ArrayList(Clip) = .empty;
                _ = try w.readMedia(child, &par, &clips);
                par.clips = clips.items;
                try w.pars.append(w.a, par);
            } else w.ignored += 1;
        }
    }

    fn newPar(w: *Walker, el: *const xmldoc.Element, inside: ?u32, link: []const u8) OOM!Par {
        return .{
            .container = inside,
            .type = try w.opsAttr(el, "type"),
            .custom_test = try w.attr(el, "customTest"),
            .link = link,
            .image_src = "",
            .id = try w.attr(el, "id"),
            .class = try w.attr(el, "class"),
            .system_required = try w.attr(el, "system-required"),
            .text_src = "",
            .text_id = "",
            .clips = &.{},
        };
    }

    fn isMedia(name: []const u8) bool {
        return mem.eql(u8, name, "text") or mem.eql(u8, name, "audio") or mem.eql(u8, name, "img");
    }

    fn readMedia(w: *Walker, el: *const xmldoc.Element, par: *Par, clips: *std.ArrayList(Clip)) OOM!bool {
        const n = el.name.local;
        if (mem.eql(u8, n, "text") and par.text_src.len == 0) {
            par.text_src = try w.attr(el, "src");
            par.text_id = try w.attr(el, "id");
        } else if (mem.eql(u8, n, "img") and par.image_src.len == 0 and w.dialect == .daisy3) {
            par.image_src = try w.attr(el, "src");
        } else if (mem.eql(u8, n, "audio")) {
            const begin = el.attr(if (w.dialect == .smil1) "clip-begin" else "clipBegin");
            const end = el.attr(if (w.dialect == .smil1) "clip-end" else "clipEnd");
            const begin_us = if (begin) |v| parseClock(v) else null;
            const end_us = if (end) |v| parseClock(v) else null;
            try clips.append(w.a, .{
                .id = try w.attr(el, "id"),
                .src = try w.attr(el, "src"),
                .begin_us = begin_us,
                .end_us = end_us,
                .malformed = (begin != null and begin_us == null) or (end != null and end_us == null),
            });
        } else return false;
        return true;
    }

    /// A `par` being read. Its content can be interrupted by a `par` of its own
    /// (`par > seq > par`, dtbsmil-2005-2.dtd), which comes between the media
    /// before it and after it; each of the parts becomes one `Par`.
    const OpenPar = struct {
        par: Par,
        clips: std.ArrayList(Clip) = .empty,
        emitted: bool = false,
        /// A `par` of its own was met inside.
        split: bool = false,
    };

    /// Recursion (through `readPar`) is bounded by `Limits.max_xml_depth`.
    fn addPar(w: *Walker, el: *const xmldoc.Element, inside: ?u32, link: []const u8) OOM!void {
        var open: OpenPar = .{ .par = try w.newPar(el, inside, link) };
        try w.readPar(el, &open);
        try w.finish(&open, false);
    }

    /// Ends a part of `open`. A part with nothing in it is kept only if it is
    /// the whole `par` (which then counts as one segment, as before).
    fn finish(w: *Walker, open: *OpenPar, nested: bool) OOM!void {
        if (nested) open.split = true;
        const empty = open.clips.items.len == 0;
        if (empty and (open.emitted or (open.split and open.par.text_src.len == 0))) return;
        var par = open.par;
        par.clips = open.clips.items;
        try w.pars.append(w.a, par);
        open.clips = .empty;
        open.emitted = true;
    }

    fn readPar(w: *Walker, el: *const xmldoc.Element, open: *OpenPar) OOM!void {
        var it = el.elements();
        while (it.next()) |child| {
            const n = child.name.local;
            if (mem.eql(u8, n, "seq")) {
                try w.readPar(child, open);
            } else if (mem.eql(u8, n, "par")) {
                try w.finish(open, true);
                try w.addPar(child, open.par.container, open.par.link);
            } else if (mem.eql(u8, n, "a")) {
                if (open.par.link.len == 0) open.par.link = try w.attr(child, "href");
                try w.readPar(child, open);
            } else if (!try w.readMedia(child, &open.par, &open.clips)) w.ignored += 1;
        }
    }
};

/// Parses a SMIL 1.0 clock value to microseconds: `npt=` prefix optional;
/// `h:mm:ss(.f)`, `mm:ss(.f)`, or a time count (`12.5s`, `250ms`, `1.5min`,
/// `2h`, bare number = seconds). Null if it is none of these or overflows.
pub fn parseClock(text: []const u8) ?u64 {
    var s = mem.trim(u8, text, " \t\r\n");
    if (mem.startsWith(u8, s, "npt=")) s = s[4..];
    if (s.len == 0) return null;

    if (mem.indexOfScalar(u8, s, ':') != null) {
        var parts = mem.splitScalar(u8, s, ':');
        var fields: [3][]const u8 = undefined;
        var n: usize = 0;
        while (parts.next()) |p| {
            if (n == 3) return null;
            fields[n] = p;
            n += 1;
        }
        if (n < 2) return null;
        var total: u64 = 0;
        // Hours are any number of digits; minutes and seconds are below 60
        // (SMIL 1.0 §4.4.1 full and partial clock values).
        for (fields[0 .. n - 1], 0..) |f, i| {
            const v = parseDigits(f) orelse return null;
            if (i != 0 or n == 2) if (v > 59) return null;
            total = std.math.add(u64, std.math.mul(u64, total, 60) catch return null, v) catch return null;
        }
        const secs = parseDecimalUs(fields[n - 1]) orelse return null;
        if (secs >= 60_000_000) return null;
        // `total` counts the whole minutes (hours already folded in).
        const whole = std.math.mul(u64, total, 60_000_000) catch return null;
        return std.math.add(u64, whole, secs) catch null;
    }
    const units = [_]struct { []const u8, u64 }{ .{ "ms", 1_000 }, .{ "min", 60_000_000 }, .{ "h", 3_600_000_000 }, .{ "s", 1_000_000 } };
    for (units) |u| if (mem.endsWith(u8, s, u[0])) {
        const v = parseDecimalUs(s[0 .. s.len - u[0].len]) orelse return null; // value in millionths of the unit
        const scaled = std.math.mul(u128, v, u[1]) catch return null;
        const out = scaled / 1_000_000;
        return std.math.cast(u64, out);
    };
    return parseDecimalUs(s);
}

/// A number of decimal digits and nothing else (`std.fmt.parseInt` also takes
/// a sign and `_`, which no clock value may have).
fn parseDigits(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    for (text) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// "12.345678" -> 12_345_678 (millionths); extra fraction digits are cut.
fn parseDecimalUs(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const dot = mem.indexOfScalar(u8, text, '.');
    const whole_text = text[0 .. dot orelse text.len];
    const frac_text = if (dot) |d| text[d + 1 ..] else "";
    if (whole_text.len == 0 and frac_text.len == 0) return null;
    const whole = if (whole_text.len == 0) 0 else parseDigits(whole_text) orelse return null;
    var frac: u64 = 0;
    var digits: usize = 0;
    for (frac_text) |c| {
        if (c < '0' or c > '9') return null;
        if (digits < 6) {
            frac = frac * 10 + (c - '0');
            digits += 1;
        }
    }
    while (digits < 6) : (digits += 1) frac *= 10;
    return std.math.add(u64, std.math.mul(u64, whole, 1_000_000) catch return null, frac) catch null;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "end values of a sequence" {
    const none: EndValues = .{};
    try testing.expectEqual(none, parseEnd(""));
    const escape = parseEnd("DTBuserEscape;list1_c.end");
    try testing.expect(escape.escapable and !escape.pause);
    try testing.expectEqualStrings("list1_c", escape.child);
    const pause = parseEnd("DTBuserResume;p3.end + 00:00:02.5");
    try testing.expect(pause.pause and !pause.escapable);
    try testing.expectEqualStrings("p3", pause.child);
    try testing.expectEqual(2_500_000, pause.pause_us.?);
    const both = parseEnd("DTBuserEscape; DTBuserResume;x.end");
    try testing.expect(both.escapable and both.pause);
    try testing.expectEqual(null, both.pause_us);
    try testing.expectEqual(none, parseEnd("click"));
    try testing.expectEqual(none, parseEnd("DTBuserResume;x.end + bogus"));
    try testing.expectEqual(none, parseEnd("DTBuserEscape;DTBuserEscape"));
    // Either order, with white space around; three items at most (§7.8.1).
    const swapped = parseEnd(" DTBuserResume;x.end;DTBuserEscape");
    try testing.expect(swapped.escapable and swapped.pause);
    try testing.expectEqualStrings("x", swapped.child);
    try testing.expectEqual(none, parseEnd("DTBuserEscape;DTBuserResume;x.end;y.end"));
    try testing.expectEqual(none, parseEnd("DTBuserEscape;DTBuserResume;x.end;DTBuserEscape"));
    // The time after a child's end needs its `+`, and the child needs an id.
    try testing.expectEqual(none, parseEnd("DTBuserResume;x.end 5s"));
    try testing.expectEqual(none, parseEnd("DTBuserResume;.end"));
    try testing.expectEqual(none, parseEnd("x.end"));
    try testing.expectEqual(none, parseEnd("DTBuserResume;x.end;y.end"));
}

test "clock values" {
    const cases = [_]struct { []const u8, ?u64 }{
        .{ "npt=0.000s", 0 },
        .{ "npt=0.888s", 888_000 },
        .{ "npt=12s", 12_000_000 },
        .{ "12.5s", 12_500_000 },
        .{ "250ms", 250_000 },
        .{ "1.5min", 90_000_000 },
        .{ "2h", 7_200_000_000 },
        .{ "7", 7_000_000 },
        .{ "0:01:02.5", 62_500_000 },
        .{ "npt=1:02:03", 3_723_000_000 },
        .{ "02:30", 150_000_000 },
        .{ "1.1234567s", 1_123_456 }, // extra digits cut
        .{ ".5s", 500_000 },
        .{ "", null },
        .{ "npt=", null },
        .{ "abc", null },
        .{ "1:2:3:4", null },
        .{ "1:xx", null },
        .{ "-1s", null },
        .{ "1.2.3s", null },
        .{ "99999999999999999999s", null },
        .{ "18446744073710s", null },
        // The edges of u64 microseconds, in every unit and in clock form.
        .{ "18446744073709.551615s", std.math.maxInt(u64) },
        .{ "18446744073709.551616s", null },
        // The whole part of a value is limited to 18446744073709 units.
        .{ "18446744073709ms", 18446744073709000 },
        .{ "18446744073710ms", null },
        .{ "307445734561min", 18446744073660000000 },
        .{ "307445734562min", null },
        .{ "5124095576h", 18446744073600000000 },
        .{ "5124095577h", null },
        .{ "5124095576:00:00", 18446744073600000000 },
        .{ "5124095577:00:00", null },
        // Digits only: no sign, no `_` (SMIL 1.0 §4.4.1, SMIL 2.0 §10.5.2).
        .{ "+5s", null },
        .{ "1_0s", null },
        .{ "1:+5:00", null },
        .{ "-0:00", null },
        .{ "-0s", null },
        .{ "1_0:00", null },
        .{ "0:00:+1", null },
        .{ "0:00:1_0", null },
        .{ "+5", null },
        // Minutes and seconds are below 60.
        .{ "0:59:59", 3_599_000_000 },
        .{ "0:60:00", null },
        .{ "0:99:99", null },
        .{ "0:00:60", null },
        .{ "59:59.999", 3_599_999_000 },
        .{ "60:00", null },
        .{ "00:60", null },
        .{ "100:00:00", 360_000_000_000 }, // hours may be any number
        .{ "1:00:59.999999", 3_659_999_999 },
        .{ "1:00:60.0", null },
    };
    for (cases) |c| try testing.expectEqual(c[1], parseClock(c[0]));
}

const sample =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<!DOCTYPE smil PUBLIC "-//W3C//DTD SMIL 1.0//EN" "SMIL10.dtd">
    \\<smil>
    \\ <head><meta name="dc:title" content="T"/><meta name="ncc:timeInThisSmil" content="00:00:25.130"/><layout><region id="r"/></layout></head>
    \\ <body><seq dur="25.130s">
    \\  <par endsync="last" id="p1"><text src="ncc.html#h1" id="t1"/>
    \\    <seq><audio src="a.mp3" clip-begin="npt=0.000s" clip-end="npt=0.888s" id="a1"/><audio src="a.mp3" clip-begin="npt=0.888s" clip-end="npt=2.5s" id="a2"/></seq></par>
    \\  <par id="p2" system-required="pagenumber-on" class="page"><text src="ncc.html#pg" id="t2"/><audio src="a.mp3" clip-begin="bogus" clip-end="npt=3s" id="a3"/></par>
    \\  <par id="p3"><img src="x.png"/></par>
    \\  <audio src="stray.mp3"/>
    \\ </seq></body>
    \\</smil>
;

test "content SMIL" {
    var s = try parse(testing.allocator, sample, "book/x.smil", .{}, null);
    defer s.deinit();
    try testing.expectEqualStrings("T", s.metaValue("dc:title").?);
    try testing.expectEqual(@as(?u64, 25_130_000), s.duration_us);
    try testing.expectEqual(@as(usize, 3), s.pars.len);
    try testing.expectEqualStrings("ncc.html#h1", s.pars[0].text_src);
    try testing.expectEqual(@as(usize, 2), s.pars[0].clips.len);
    try testing.expectEqual(@as(?u64, 1_612_000), s.pars[0].clips[1].durationUs());
    try testing.expectEqualStrings("pagenumber-on", s.pars[1].system_required);
    try testing.expectEqual(@as(?u64, null), s.pars[1].clips[0].begin_us);
    try testing.expectEqual(@as(?u64, null), s.pars[1].clips[0].durationUs());
    try testing.expectEqual(@as(usize, 0), s.pars[2].clips.len);
    try testing.expectEqual(@as(u32, 2), s.ignored_elements); // img in par, stray audio under seq
    try testing.expectEqual(@as(u64, 888_000 + 1_612_000), s.audioDurationUs());
}

test "a par inside a seq inside a par keeps its place" {
    // dtbsmil-2005-2.dtd: par (seq|...)+, seq (par|seq|...)+.
    var s = try parse(testing.allocator,
        \\<smil xmlns="http://www.w3.org/2001/SMIL20/"><body><seq><par id="outer" class="o"><text src="n.html#a" id="ta"/>
        \\<seq><audio id="x1" src="a.mp3" clipBegin="0s" clipEnd="1s"/>
        \\<par id="inner"><text src="n.html#b" id="tb"/><audio src="a.mp3" clipBegin="1s" clipEnd="60s"/></par>
        \\<audio id="x3" src="a.mp3" clipBegin="60s" clipEnd="61s"/></seq></par>
        \\<par id="after"><audio src="a.mp3" clipBegin="61s" clipEnd="62s"/></par></seq></body></smil>
    , "x.smil", .{}, null);
    defer s.deinit();
    try testing.expectEqual(@as(u32, 0), s.ignored_elements);
    try testing.expectEqual(4, s.pars.len);
    // The media before the inner par, the inner par, the media after it.
    try testing.expectEqualStrings("outer", s.pars[0].id);
    try testing.expectEqualStrings("n.html#a", s.pars[0].text_src);
    try testing.expectEqualStrings("x1", s.pars[0].clips[0].id);
    try testing.expectEqual(1, s.pars[0].clips.len);
    try testing.expectEqualStrings("inner", s.pars[1].id);
    try testing.expectEqualStrings("n.html#b", s.pars[1].text_src);
    try testing.expectEqual(@as(?u64, 59_000_000), s.pars[1].clips[0].durationUs());
    try testing.expectEqualStrings("outer", s.pars[2].id);
    try testing.expectEqualStrings("x3", s.pars[2].clips[0].id);
    try testing.expectEqualStrings("o", s.pars[2].class);
    try testing.expectEqualStrings("after", s.pars[3].id);
    try testing.expectEqual(@as(u64, 62_000_000), s.audioDurationUs());

    // A par with nothing before its inner par, or nothing after, adds no empty part.
    var t = try parse(testing.allocator,
        \\<smil><body><par id="o"><seq><par id="i"><audio src="a.mp3"/></par></seq></par>
        \\<par id="e"/></body></smil>
    , "x.smil", .{}, null);
    defer t.deinit();
    try testing.expectEqual(2, t.pars.len);
    try testing.expectEqualStrings("i", t.pars[0].id);
    try testing.expectEqualStrings("e", t.pars[1].id);
    try testing.expectEqual(0, t.pars[1].clips.len);
    var u = try parse(testing.allocator, "<smil><body><par id='o'><text src='n.html#a'/><par id='i'/></par></body></smil>", "x.smil", .{}, null);
    defer u.deinit();
    try testing.expectEqual(2, u.pars.len); // the text of o is kept, then i
    try testing.expectEqualStrings("o", u.pars[0].id);
    try testing.expectEqualStrings("i", u.pars[1].id);
}

test "clips that cannot be read are marked" {
    var s = try parse(testing.allocator,
        \\<smil><body><seq><par><audio src="a.mp3" clip-begin="junk" clip-end="3s"/><audio src="a.mp3" clip-begin="1s" clip-end="x"/>
        \\<audio src="a.mp3" clip-begin="9s" clip-end="2s"/><audio src="a.mp3" clip-end="1s"/><audio src="a.mp3"/></par></seq></body></smil>
    , "x.smil", .{}, null);
    defer s.deinit();
    const clips = s.pars[0].clips;
    try testing.expect(clips[0].malformed and clips[1].malformed);
    try testing.expect(!clips[2].malformed and !clips[3].malformed and !clips[4].malformed);
    try testing.expectEqual(@as(?u64, null), clips[2].durationUs()); // reversed
    try testing.expectEqual(@as(?u64, null), clips[3].durationUs()); // begin absent
}

test "master SMIL refs" {
    var s = try parse(testing.allocator, "<smil><head/><body><ref title='A' src='a.smil#x' id='r1'/><ref src='b.smil'/></body></smil>", "master.smil", .{}, null);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 2), s.refs.len);
    try testing.expectEqualStrings("a.smil#x", s.refs[0].src);
    try testing.expectEqualStrings("", s.refs[1].title);
}

test "DAISY 3: namespace, clipBegin, skippable and escapable structure" {
    var s = try parse(testing.allocator,
        \\<smil xmlns="http://www.w3.org/2001/SMIL20/"><head><customAttributes><customTest id="pagenum" defaultState="false"/></customAttributes></head><body>
        \\<seq id="m"><seq class="table" end="DTBuserEscape;p2.end"><par id="p1" customTest="pagenum"><text src="b.xml#a"/><audio src="a.mp3" clipBegin="0:00:01" clipEnd="0:00:02"/></par>
        \\<a href="#p1"><par id="p2"><img src="i.png"/></par></a></seq><audio src="b.mp3" clipBegin="1s" clipEnd="3s"/></seq></body></smil>
    , "x.smil", .{}, null);
    defer s.deinit();
    try testing.expectEqual(Dialect.daisy3, s.dialect);
    try testing.expect(!s.custom_tests[0].default_state);
    try testing.expectEqual(3, s.pars.len);
    try testing.expectEqualStrings("pagenum", s.pars[0].custom_test);
    try testing.expectEqualStrings("table", s.containers[s.pars[0].container.?].class);
    try testing.expectEqual(0, s.containers[s.pars[0].container.?].parent.?);
    try testing.expectEqualStrings("#p1", s.pars[1].link);
    try testing.expectEqualStrings("i.png", s.pars[1].image_src);
    try testing.expectEqual(3_000_000, s.audioDurationUs());
}

test "EPUB media overlay" {
    var s = try parse(testing.allocator,
        \\<smil xmlns="http://www.w3.org/ns/SMIL" xmlns:epub="http://www.idpf.org/2007/ops" version="3.0"><body epub:textref="c.xhtml">
        \\<seq epub:textref="c.xhtml#s" epub:type="footnote"><par epub:type="pagebreak"><text src="c.xhtml#p"/><audio src="a.mp3" clipEnd="5s"/></par></seq></body></smil>
    , "o.smil", .{}, null);
    defer s.deinit();
    try testing.expectEqual(Dialect.overlay, s.dialect);
    try testing.expectEqualStrings("pagebreak", s.pars[0].type);
    const inner = s.containers[s.pars[0].container.?];
    try testing.expectEqualStrings("footnote", inner.type);
    try testing.expectEqualStrings("c.xhtml", s.containers[inner.parent.?].textref);
    try testing.expectEqual(null, s.pars[0].clips[0].begin_us);
}

test "invalid" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, parse(testing.allocator, "<html/>", "x.smil", .{}, &d));
    try testing.expectEqual(diagnostics.Code.daisy_smil_invalid, d.code.?);
    try testing.expectError(error.InvalidPublication, parse(testing.allocator, "<smil xmlns='urn:x'/>", "x.smil", .{}, &d));
    try testing.expectError(error.MalformedDocument, parse(testing.allocator, "<smil>", "x.smil", .{}, &d));
    var s = try parse(testing.allocator, "<smil/>", "x.smil", .{}, null);
    s.deinit();
}

test "out of memory is clean" {
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (parse(fa.allocator(), sample, "x.smil", .{}, null)) |ok| {
            var s = ok;
            s.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}
