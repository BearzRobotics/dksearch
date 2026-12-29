//! The presentation a project starts from (docs/decisions/0128), as a `.pptx` dksearch writes itself: a title slide,
//! a slide for each source and the list of sources. What a person must fill in stands in square brackets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ziparchive = @import("ziparchive.zig");
const projects = @import("projects.zig");

/// Sources given a slide of their own; the list at the end holds the rest.
const max_source_slides = 40;
const per_list_slide = 6;
const max_words = 500;

const xml = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n";
const ns = "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\"";
const rels_open = xml ++ "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">";
const rel_type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/";
const tree_open = "<p:spTree><p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>";

fn escape(arena: Allocator, out: *std.ArrayList(u8), words: []const u8) Allocator.Error!void {
    for (words) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        0...0x1f => try out.append(arena, ' '),
        else => try out.append(arena, c),
    };
}

/// A shape holding the slide's title or its body, `text` a paragraph a line.
fn shape(arena: Allocator, out: *std.ArrayList(u8), id: u8, name: []const u8, placeholder: []const u8, place: []const u8, text: []const u8) Allocator.Error!void {
    try out.print(arena, "<p:sp><p:nvSpPr><p:cNvPr id=\"{d}\" name=\"{s}\"/><p:cNvSpPr><a:spLocks noGrp=\"1\"/></p:cNvSpPr><p:nvPr><p:ph {s}/></p:nvPr></p:nvSpPr><p:spPr>{s}</p:spPr><p:txBody><a:bodyPr><a:normAutofit/></a:bodyPr><a:lstStyle/>", .{ id, name, placeholder, place });
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try out.appendSlice(arena, "<a:p><a:r><a:t>");
        try escape(arena, out, line);
        try out.appendSlice(arena, "</a:t></a:r></a:p>");
    }
    try out.appendSlice(arena, "</p:txBody></p:sp>");
}

const Slide = struct { title: []const u8, body: []const u8 };

/// `words` cut at a space to about a slide's worth.
fn short(arena: Allocator, words: []const u8) Allocator.Error![]const u8 {
    if (words.len <= max_words) return words;
    var end: usize = std.mem.lastIndexOfScalar(u8, words[0..max_words], ' ') orelse max_words;
    while (end > 0 and (words[end] & 0xC0) == 0x80) end -= 1;
    return std.mem.concat(arena, u8, &.{ words[0..end], " \u{2026}" });
}

fn plan(arena: Allocator, project: ?projects.Project) Allocator.Error![]const Slide {
    var out: std.ArrayList(Slide) = .empty;
    const list = if (project) |p| p.sources else &.{};
    const name = if (project) |p| p.title else "";
    try out.append(arena, .{ .title = if (name.len > 0) name else "[Title]", .body = "[Your name]\n[Date]" });
    try out.append(arena, .{ .title = "The question", .body = "[What is asked, and what you hold.]" });
    for (list[0..@min(list.len, max_source_slides)]) |s| {
        const held = if (s.passage.len > 0) s.passage else if (s.note.len > 0) s.note else "[What it holds]";
        const cited = s.cite.len > 0 and !std.mem.eql(u8, s.cite, s.title);
        try out.append(arena, .{ .title = if (s.title.len > 0) s.title else s.cite, .body = if (cited) try std.fmt.allocPrint(arena, "{s}\n{s}", .{ s.cite, try short(arena, held) }) else try short(arena, held) });
    }
    try out.append(arena, .{ .title = "The strongest objection", .body = "[Put the other side as its best defender would, then answer it.]" });
    var at: usize = 0;
    while (at < list.len) : (at += per_list_slide) {
        var body: std.ArrayList(u8) = .empty;
        for (list[at..@min(list.len, at + per_list_slide)]) |s| {
            if (body.items.len > 0) try body.append(arena, '\n');
            if (s.cite.len > 0 and !std.mem.eql(u8, s.cite, s.title)) try body.print(arena, "{s}, {s}", .{ s.title, s.cite }) else try body.appendSlice(arena, s.title);
        }
        try out.append(arena, .{ .title = "Sources", .body = body.items });
    }
    if (list.len == 0) try out.append(arena, .{ .title = "Sources", .body = "[Sources]" });
    return out.items;
}

fn colour(arena: Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) Allocator.Error!void {
    try out.print(arena, "<a:{s}><a:srgbClr val=\"{s}\"/></a:{s}>", .{ name, value, name });
}

/// The theme a presentation must have: colours, fonts and plain fills and lines.
fn theme(arena: Allocator) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, xml ++ "<a:theme xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" name=\"dksearch\"><a:themeElements><a:clrScheme name=\"dksearch\">");
    for ([_][2][]const u8{ .{ "dk1", "000000" }, .{ "lt1", "FFFFFF" }, .{ "dk2", "1F2A44" }, .{ "lt2", "EEEEEE" }, .{ "accent1", "257DE0" }, .{ "accent2", "F47230" }, .{ "accent3", "00B894" }, .{ "accent4", "F2A600" }, .{ "accent5", "EE7FAC" }, .{ "accent6", "6A4CE2" }, .{ "hlink", "0563C1" }, .{ "folHlink", "954F72" } }) |c| try colour(arena, &out, c[0], c[1]);
    const font = "<a:latin typeface=\"Georgia\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/>";
    const fill = "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>";
    const line = "<a:ln w=\"9525\">" ++ fill ++ "</a:ln>";
    const effect = "<a:effectStyle><a:effectLst/></a:effectStyle>";
    try out.appendSlice(arena, "</a:clrScheme><a:fontScheme name=\"dksearch\"><a:majorFont>" ++ font ++ "</a:majorFont><a:minorFont>" ++ font ++ "</a:minorFont></a:fontScheme><a:fmtScheme name=\"dksearch\"><a:fillStyleLst>" ++ fill ++ fill ++ fill ++ "</a:fillStyleLst><a:lnStyleLst>" ++ line ++ line ++ line ++ "</a:lnStyleLst><a:effectStyleLst>" ++ effect ++ effect ++ effect ++ "</a:effectStyleLst><a:bgFillStyleLst>" ++ fill ++ fill ++ fill ++ "</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>");
    return out.items;
}

/// A slide 13⅓ by 7½ inches, in EMU: where the title and the body stand.
const title_place = "<a:xfrm><a:off x=\"838200\" y=\"365125\"/><a:ext cx=\"10515600\" cy=\"1325563\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom>";
const body_place = "<a:xfrm><a:off x=\"838200\" y=\"1825625\"/><a:ext cx=\"10515600\" cy=\"4351338\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom>";

const master = xml ++ "<p:sldMaster " ++ ns ++ "><p:cSld><p:bg><p:bgPr><a:solidFill><a:schemeClr val=\"bg1\"/></a:solidFill><a:effectLst/></p:bgPr></p:bg>" ++ tree_open ++ "</p:spTree></p:cSld><p:clrMap bg1=\"lt1\" tx1=\"dk1\" bg2=\"lt2\" tx2=\"dk2\" accent1=\"accent1\" accent2=\"accent2\" accent3=\"accent3\" accent4=\"accent4\" accent5=\"accent5\" accent6=\"accent6\" hlink=\"hlink\" folHlink=\"folHlink\"/><p:sldLayoutIdLst><p:sldLayoutId id=\"2147483649\" r:id=\"rId1\"/></p:sldLayoutIdLst><p:txStyles><p:titleStyle><a:lvl1pPr><a:defRPr sz=\"3600\" b=\"1\"><a:solidFill><a:schemeClr val=\"tx2\"/></a:solidFill><a:latin typeface=\"+mj-lt\"/></a:defRPr></a:lvl1pPr></p:titleStyle><p:bodyStyle><a:lvl1pPr marL=\"0\" indent=\"0\"><a:spcBef><a:spcPts val=\"1200\"/></a:spcBef><a:buNone/><a:defRPr sz=\"2000\"><a:solidFill><a:schemeClr val=\"tx1\"/></a:solidFill><a:latin typeface=\"+mn-lt\"/></a:defRPr></a:lvl1pPr></p:bodyStyle><p:otherStyle/></p:txStyles></p:sldMaster>";

pub fn make(arena: Allocator, project: ?projects.Project) Allocator.Error![]const u8 {
    const slides = try plan(arena, project);
    var files: std.ArrayList([2][]const u8) = .empty;
    var types: std.ArrayList(u8) = .empty;
    var ids: std.ArrayList(u8) = .empty;
    var rels: std.ArrayList(u8) = .empty;
    const main = "application/vnd.openxmlformats-officedocument.presentationml.";
    try types.appendSlice(arena, xml ++ "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/ppt/presentation.xml\" ContentType=\"" ++ main ++ "presentation.main+xml\"/><Override PartName=\"/ppt/slideMasters/slideMaster1.xml\" ContentType=\"" ++ main ++ "slideMaster+xml\"/><Override PartName=\"/ppt/slideLayouts/slideLayout1.xml\" ContentType=\"" ++ main ++ "slideLayout+xml\"/><Override PartName=\"/ppt/theme/theme1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.theme+xml\"/>");
    try rels.appendSlice(arena, rels_open ++ "<Relationship Id=\"rId1\" Type=\"" ++ rel_type ++ "slideMaster\" Target=\"slideMasters/slideMaster1.xml\"/>");
    for (slides, 1..) |slide, n| {
        var page: std.ArrayList(u8) = .empty;
        try page.appendSlice(arena, xml ++ "<p:sld " ++ ns ++ "><p:cSld>" ++ tree_open);
        try shape(arena, &page, 2, "Title", "type=\"title\"", title_place, slide.title);
        try shape(arena, &page, 3, "Body", "type=\"body\" idx=\"1\"", body_place, slide.body);
        try page.appendSlice(arena, "</p:spTree></p:cSld></p:sld>");
        try files.append(arena, .{ try std.fmt.allocPrint(arena, "ppt/slides/slide{d}.xml", .{n}), page.items });
        try files.append(arena, .{ try std.fmt.allocPrint(arena, "ppt/slides/_rels/slide{d}.xml.rels", .{n}), rels_open ++ "<Relationship Id=\"rId1\" Type=\"" ++ rel_type ++ "slideLayout\" Target=\"../slideLayouts/slideLayout1.xml\"/></Relationships>" });
        try types.print(arena, "<Override PartName=\"/ppt/slides/slide{d}.xml\" ContentType=\"" ++ main ++ "slide+xml\"/>", .{n});
        try ids.print(arena, "<p:sldId id=\"{d}\" r:id=\"rId{d}\"/>", .{ 255 + n, n + 1 });
        try rels.print(arena, "<Relationship Id=\"rId{d}\" Type=\"" ++ rel_type ++ "slide\" Target=\"slides/slide{d}.xml\"/>", .{ n + 1, n });
    }
    try types.appendSlice(arena, "</Types>");
    try rels.print(arena, "<Relationship Id=\"rId{d}\" Type=\"" ++ rel_type ++ "theme\" Target=\"theme/theme1.xml\"/></Relationships>", .{slides.len + 2});
    try files.appendSlice(arena, &.{
        .{ "[Content_Types].xml", types.items },
        .{ "_rels/.rels", rels_open ++ "<Relationship Id=\"rId1\" Type=\"" ++ rel_type ++ "officeDocument\" Target=\"ppt/presentation.xml\"/></Relationships>" },
        .{ "ppt/presentation.xml", try std.fmt.allocPrint(arena, xml ++ "<p:presentation " ++ ns ++ "><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst><p:sldIdLst>{s}</p:sldIdLst><p:sldSz cx=\"12192000\" cy=\"6858000\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/></p:presentation>", .{ids.items}) },
        .{ "ppt/_rels/presentation.xml.rels", rels.items },
        .{ "ppt/slideMasters/slideMaster1.xml", master },
        .{ "ppt/slideMasters/_rels/slideMaster1.xml.rels", rels_open ++ "<Relationship Id=\"rId1\" Type=\"" ++ rel_type ++ "slideLayout\" Target=\"../slideLayouts/slideLayout1.xml\"/><Relationship Id=\"rId2\" Type=\"" ++ rel_type ++ "theme\" Target=\"../theme/theme1.xml\"/></Relationships>" },
        .{ "ppt/slideLayouts/slideLayout1.xml", xml ++ "<p:sldLayout " ++ ns ++ " type=\"obj\"><p:cSld name=\"Title and content\">" ++ tree_open ++ "</p:spTree></p:cSld></p:sldLayout>" },
        .{ "ppt/slideLayouts/_rels/slideLayout1.xml.rels", rels_open ++ "<Relationship Id=\"rId1\" Type=\"" ++ rel_type ++ "slideMaster\" Target=\"../slideMasters/slideMaster1.xml\"/></Relationships>" },
        .{ "ppt/theme/theme1.xml", try theme(arena) },
    });
    return ziparchive.storedZip(arena, files.items);
}

test "a presentation has a slide a source, and the list of them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: projects.Project = .{ .title = "Travel & <rights>", .sources = &.{.{ .id = 1, .title = "Ash v. Elm", .cite = "1 U.S. 1", .passage = "A road is open." }} };
    const file = try make(a, p);
    for ([_][]const u8{ "Travel &amp; &lt;rights&gt;", ">A road is open.<", ">Ash v. Elm, 1 U.S. 1<", "ppt/slides/slide5.xml" }) |part| try std.testing.expect(std.mem.indexOf(u8, file, part) != null);
    try std.testing.expect(std.mem.indexOf(u8, file, "ppt/slides/slide6.xml") == null);
    try std.testing.expect(std.mem.indexOf(u8, try make(a, null), ">[Sources]<") != null);
}
