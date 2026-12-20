//! The Texas codes and constitution, from the ZIPped chapter files the Legislature offers as HTML (`PE.htm.zip`;
//! docs/decisions/0096). A section starts at a paragraph whose bold link reads `Sec. 19.02.  MURDER.` (`Art.` in
//! the Code of Criminal Procedure and the civil statutes); centred lines are the headings above. Pure.

const std = @import("std");
const Allocator = std.mem.Allocator;
const doc = @import("../../document.zig");
const htmltext = @import("../../htmltext.zig");
const citations = @import("../../citations.zig");

/// Chapter files left beside their replacements are not the law.
pub fn wanted(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".htm") and std.ascii.findIgnoreCase(name, "_old") == null;
}

const Heading = struct { number: []const u8, caption: []const u8, url: []const u8 };

/// What a paragraph is: the start of a section, a heading above sections, or part of the text.
const Kind = union(enum) { section: Heading, heading: []const u8, text };

/// `preamble`: no section has started yet in this file.
fn kindOf(a: Allocator, chunk: []const u8, preamble: bool) Allocator.Error!Kind {
    const open = std.mem.indexOfScalar(u8, chunk, '>') orelse return .text;
    const tag = chunk[0..open];
    // After the tag: in a damaged file the first `>` may be the one of `</p>`.
    const end = std.mem.indexOfPos(u8, chunk, open + 1, "</p>") orelse chunk.len;
    if (std.mem.indexOf(u8, tag, "class=\"center\"") != null) {
        if (end <= open) return .text;
        const words = try plain(a, chunk[open + 1 .. end]);
        if (preamble or std.mem.indexOf(u8, tag, "font-weight:bold") != null) return .{ .heading = words };
        // Some codes do not embolden their headings. A centred line inside a section (a form's) is left in it
        // unless it names a division.
        for ([_][]const u8{ "TITLE ", "SUBTITLE ", "CHAPTER ", "SUBCHAPTER ", "PART ", "ARTICLE " }) |w| if (std.mem.startsWith(u8, words, w)) return .{ .heading = words };
        return .text;
    }
    // The link must open the paragraph.
    const inside = std.mem.trimStart(u8, chunk[open + 1 .. end], " \t\r\n");
    if (!std.mem.startsWith(u8, inside, "<a ")) return .text;
    const link_end = std.mem.indexOfScalar(u8, inside, '>') orelse return .text;
    const link = inside[0..link_end];
    if (std.mem.indexOf(u8, link, "font-weight:bold") == null) return .text;
    const close = std.mem.indexOf(u8, inside, "</a>") orelse return .text;
    if (close <= link_end) return .text;
    const words = try plain(a, inside[link_end + 1 .. close]);
    const rest = if (std.mem.startsWith(u8, words, "Sec.")) words[4..] else if (std.mem.startsWith(u8, words, "Art.")) words[4..] else return .text;
    const s = std.mem.trimStart(u8, rest, " ");
    var n: usize = 0;
    while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or s[n] == '.' or s[n] == '-')) n += 1;
    const number = std.mem.trimEnd(u8, s[0..n], ".");
    if (number.len == 0 or !std.ascii.isDigit(number[0])) return .text;
    var url: []const u8 = "";
    if (std.mem.indexOf(u8, link, "href=\"")) |i| {
        const from = link[i + 6 ..];
        const to = std.mem.indexOfScalar(u8, from, '"') orelse 0;
        if (std.mem.startsWith(u8, from, "https://statutes.capitol.texas.gov/")) url = from[0..to];
    }
    return .{ .section = .{ .number = number, .caption = std.mem.trim(u8, s[n..], " ."), .url = url } };
}

fn plain(a: Allocator, html: []const u8) Allocator.Error![]const u8 {
    const t = try htmltext.toText(a, html);
    // The files put two spaces after a period; one is enough.
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, t, " \t\r");
    while (it.next()) |word| {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, ' ');
        try out.appendSlice(a, word);
    }
    return std.mem.trim(u8, out.items, " \n");
}

/// `CIVIL PRACTICE AND REMEDIES CODE` as `Civil Practice and Remedies Code`.
fn titleCase(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, s);
    var start = true;
    for (out, 0..) |*c, i| {
        if (!start) c.* = std.ascii.toLower(c.*);
        start = c.* == ' ' or c.* == '-';
        if (i > 0 and out[i - 1] == ' ') for ([_][]const u8{ "and ", "of ", "the " }) |small| {
            if (std.ascii.startsWithIgnoreCase(s[i..], small)) c.* = std.ascii.toLower(c.*);
        };
    }
    return out;
}

/// Reads one chapter file, `pe.19.htm`, giving each section to `sink.document`. Returns how many there were.
/// `sink` is as for `uslaw.Reader`; `scratch` is reset for each section.
pub fn run(gpa: Allocator, sink: anytype, file_name: []const u8, html: []const u8, max_text: usize) error{ OutOfMemory, Stopped }!usize {
    var keep_state = std.heap.ArenaAllocator.init(gpa);
    defer keep_state.deinit();
    const keep = keep_state.allocator();
    var item_state = std.heap.ArenaAllocator.init(gpa);
    defer item_state.deinit();

    const dot = std.mem.indexOfScalar(u8, file_name, '.') orelse return 0;
    const code = try std.ascii.allocUpperString(keep, file_name[0..dot]);
    const constitution = std.mem.eql(u8, code, "CN");

    // The headings in force: the code, its title, chapter and whatever lies between them.
    var headings: std.ArrayList([]const u8) = .empty;
    var law: []const u8 = "";
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    var current: ?Heading = null;
    var crumbs: []const u8 = "";
    var from: usize = 0;
    var count: usize = 0;
    var any = false;
    // `bc.121.v2.htm` is another version of chapter 121.
    const version = blk: {
        const stem = file_name[0 .. std.mem.lastIndexOfScalar(u8, file_name, '.') orelse file_name.len];
        const last_dot = std.mem.lastIndexOfScalar(u8, stem, '.') orelse break :blk "";
        const v = stem[last_dot + 1 ..];
        break :blk if (v.len > 1 and v[0] == 'v' and std.ascii.isDigit(v[1])) v else "";
    };
    var at = std.mem.indexOf(u8, html, "<p ") orelse return 0;
    while (true) {
        const next = std.mem.indexOfPos(u8, html, at + 3, "<p ");
        const last = next == null and at >= html.len;
        const kind: Kind = if (last) .{ .heading = "" } else try kindOf(keep, html[at .. next orelse html.len], !any);
        if (kind != .text) {
            if (current) |h| {
                current = null;
                _ = item_state.reset(.retain_capacity);
                const a = item_state.allocator();
                const body = try plain(a, html[from..at]);
                const article = if (std.mem.indexOfScalar(u8, h.url, '#')) |i| h.url[i + 1 ..] else "";
                const art = article[0 .. std.mem.indexOfScalar(u8, article, '.') orelse article.len];
                const cite = if (constitution)
                    try std.fmt.allocPrint(a, "Tex. Const. art. {s}, § {s}", .{ art, h.number })
                else if (std.mem.eql(u8, code, "CR"))
                    try std.fmt.allocPrint(a, "Tex. Code Crim. Proc. art. {s}", .{h.number})
                else if (std.mem.eql(u8, code, "CV"))
                    try std.fmt.allocPrint(a, "Tex. Rev. Civ. Stat. art. {s}", .{h.number})
                else
                    try std.fmt.allocPrint(a, "Tex. {s} § {s}", .{ law, h.number });
                var id = if (constitution)
                    try std.fmt.allocPrint(a, "tx:CN:{s}:{s}", .{ art, h.number })
                else
                    try std.fmt.allocPrint(a, "tx:{s}:{s}", .{ code, h.number });
                if (version.len > 0) id = try std.fmt.allocPrint(a, "{s}:{s}", .{ id, version });
                // A number enacted twice stands twice in its chapter.
                const got = try seen.getOrPut(keep, try keep.dupe(u8, id));
                got.value_ptr.* = if (got.found_existing) got.value_ptr.* + 1 else 1;
                if (got.value_ptr.* > 1) id = try std.fmt.allocPrint(a, "{s}:{d}", .{ id, got.value_ptr.* });
                var title = if (h.caption.len > 0) try std.fmt.allocPrint(a, "{s}. {s}", .{ cite, h.caption }) else cite;
                if (version.len > 0) title = try std.fmt.allocPrint(a, "{s} (version {s})", .{ title, version[1..] });
                const text = try std.fmt.allocPrint(a, "{s}\n\n{s}\n\n{s}", .{ title, crumbs, body });
                if (text.len > max_text) sink.tooLarge(id) else if (body.len > 0) {
                    var extra: std.ArrayList(doc.Extra) = .empty;
                    const fields = [_]doc.Extra{
                        .{ .key = "domain_limit", .value = "none" },
                        .{ .key = "jurisdiction", .value = "Texas" },
                        .{ .key = "cite", .value = cite },
                        .{ .key = "section", .value = h.number },
                        .{ .key = "law", .value = law },
                        .{ .key = "status", .value = if (std.mem.startsWith(u8, h.caption, "(Repealed")) "repealed" else "current" },
                    };
                    for (fields) |f| if (f.value.len > 0) try extra.append(a, f);
                    var cited: citations.Found = .{ .arena = a };
                    try cited.scan(body);
                    try cited.appendTo(&extra);
                    count += 1;
                    switch (sink.document(.{
                        .connector = "",
                        .source_id = id,
                        .source_dataset = "Texas Statutes",
                        .canonical_url = if (h.url.len > 0) h.url else null,
                        .title = title,
                        .text = text,
                        .content_type = "text/plain",
                        .extra = extra.items,
                    })) {
                        .ok => {},
                        .stopped => return error.Stopped,
                        .out_of_memory => return error.OutOfMemory,
                    }
                }
            }
            if (last) break;
            switch (kind) {
                .section => |h| {
                    current = h;
                    any = true;
                    from = at;
                    crumbs = try std.mem.join(keep, " > ", headings.items);
                },
                .heading => |words| if (words.len > 0) {
                    if (headings.items.len == 0) law = try titleCase(keep, words);
                    // A new heading of a kind replaces the earlier one and everything under it.
                    const first = words[0 .. std.mem.indexOfScalar(u8, words, ' ') orelse words.len];
                    for (headings.items, 0..) |old, i| if (std.mem.startsWith(u8, old, first) and old.len > first.len and old[first.len] == ' ') {
                        headings.shrinkRetainingCapacity(i);
                        break;
                    };
                    try headings.append(keep, words);
                },
                .text => unreachable,
            }
        }
        at = next orelse html.len;
    }
    return count;
}

const testing = std.testing;

const Collect = struct {
    arena: Allocator,
    docs: *std.ArrayList(doc.Document),

    pub fn document(self: Collect, d: doc.Document) @import("uslaw.zig").Step {
        const c = d.clone(self.arena) catch return .out_of_memory;
        self.docs.append(self.arena, c) catch return .out_of_memory;
        return .ok;
    }
    pub fn tooLarge(_: Collect, _: []const u8) void {}
};

fn extraOf(d: doc.Document, key: []const u8) []const u8 {
    for (d.extra) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
    return "";
}

test "the sections of a chapter, the headings over them, and a number that stands twice" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var docs: std.ArrayList(doc.Document) = .empty;
    const anchor = "<p class=\"left\"><a name=\"1\"></a><a name=\"2\"></a></p>";
    const link = "<p style=\"text-indent:7ex;\" class=\"left\"><a target=\"_blank\" href=\"https://statutes.capitol.texas.gov/Docs/PE/htm/PE.19.htm#19.02\" style=\"color:inherit;font-weight:bold;\">";
    const head = "<p class=\"center\" style=\"font-weight:bold;\">";
    const html = "<html><head><title>x</title></head><body><pre>" ++ head ++ "PENAL CODE</p>" ++ head ++ "CHAPTER 19. CRIMINAL HOMICIDE</p>" ++
        head ++ "SUBCHAPTER A. ONE</p>" ++ anchor ++ link ++ "Sec. 19.02.  MURDER.</a>  (a)  A person commits murder; see 18 U.S.C. § 1111.</p><p class=\"left\">(b) More.</p><table><tr><td>Grade</td></tr></table>" ++
        head ++ "SUBCHAPTER B. TWO</p>" ++ anchor ++ link ++ "Sec. 19.02.  (Repealed.)</a></p></pre></body></html>";
    const sink: Collect = .{ .arena = a, .docs = &docs };
    try testing.expectEqual(@as(usize, 2), try run(testing.allocator, sink, "pe.19.htm", html, 1 << 20));
    const d = docs.items;
    try testing.expectEqualStrings("tx:PE:19.02", d[0].source_id);
    try testing.expectEqualStrings("Tex. Penal Code § 19.02. MURDER", d[0].title.?);
    try testing.expect(std.mem.indexOf(u8, d[0].text.?, "PENAL CODE > CHAPTER 19. CRIMINAL HOMICIDE > SUBCHAPTER A. ONE\n\nSec. 19.02. MURDER.") != null);
    try testing.expect(std.mem.indexOf(u8, d[0].text.?, "Grade") != null);
    try testing.expect(std.mem.indexOf(u8, d[0].text.?, "SUBCHAPTER B") == null);
    try testing.expectEqualStrings("18 U.S.C. § 1111", extraOf(d[0], "cites"));
    try testing.expectEqualStrings("tx:PE:19.02:2", d[1].source_id);
    try testing.expectEqualStrings("repealed", extraOf(d[1], "status"));
    try testing.expect(std.mem.indexOf(u8, d[1].text.?, "SUBCHAPTER A") == null);
    try testing.expectEqualStrings("Civil Practice and Remedies Code", try titleCase(a, "CIVIL PRACTICE AND REMEDIES CODE"));
    try testing.expect(!wanted("pe.22_old.htm"));
    // A paragraph whose tag never closes (found by the fuzzer).
    try testing.expectEqual(@as(usize, 0), try run(testing.allocator, sink, "pe.1.htm", "<p cCODE</p>", 1 << 20));

    // Headings without bold, a centred line of a form inside a section, and another version of a chapter.
    docs.clearRetainingCapacity();
    const thin = "<p class=\"center\">FAMILY CODE</p><p class=\"center\">CHAPTER 104. EVIDENCE</p>" ++ anchor ++ link ++
        "Sec. 104.001.  RULES.</a> Text.</p><p class=\"center\">STATEMENT OF CONSENT</p><p class=\"left\">Signed.</p>";
    _ = try run(testing.allocator, sink, "fa.104.v2.htm", thin, 1 << 20);
    try testing.expectEqualStrings("tx:FA:104.001:v2", docs.items[0].source_id);
    try testing.expectEqualStrings("Tex. Family Code § 104.001. RULES (version 2)", docs.items[0].title.?);
    try testing.expect(std.mem.indexOf(u8, docs.items[0].text.?, "STATEMENT OF CONSENT") != null);
}
