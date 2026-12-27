// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
const std = @import("std");
const testing = std.testing;

const validate = @import("validate.zig");
const zip = @import("zip.zig");

const container = "<container version='1.0' xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='p.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";

const good_opf =
    \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u">
    \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
    \\<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>
    \\<manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest>
    \\<spine><itemref idref="n"/></spine></package>
;
const good_nav = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><title>T</title></head><body><nav epub:type='toc'><ol><li><a href='nav.xhtml#h'>One</a></li></ol></nav><h1 id='h'>One</h1></body></html>";

fn report(opf: []const u8, nav: []const u8, extra: []const zip.TestZip.Spec) !validate.Report {
    var specs: std.ArrayList(zip.TestZip.Spec) = .empty;
    defer specs.deinit(testing.allocator);
    try specs.appendSlice(testing.allocator, &.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = opf },
        .{ .name = "nav.xhtml", .data = nav },
    });
    try specs.appendSlice(testing.allocator, extra);
    const file = try zip.testArchive(specs.items);
    defer testing.allocator.free(file);
    return validate.validate(testing.allocator, file, .{});
}

test "a conforming publication has no findings" {
    var r = try report(good_opf, good_nav, &.{});
    defer r.deinit();
    for (r.findings) |f| std.debug.print("{f}\n", .{f});
    try testing.expectEqual(0, r.findings.len);
}

test "faults are found" {
    const opf =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="none">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title></dc:title>
        \\<meta property="x:y">1</meta><meta property="rendition:layout">sideways</meta></metadata>
        \\<manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav mathml"/>
        \\<item id="a" href="a.xhtml" media-type="application/xhtml+xml" fallback="a"/>
        \\<item id="n" href="gone.png" media-type="image/png" properties="cover-image"/>
        \\<item id="r" href="http://x/y.png" media-type="image/png"/></manifest>
        \\<spine><itemref idref="n"/><itemref idref="zz"/></spine></package>
    ;
    const nav = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><body><nav epub:type='toc'><ol><li><a href='a.xhtml#nowhere'>One</a></li></ol></nav><img src='http://x/z.png'/><script/><p id='d'/><p id='d'/></body></html>";
    var r = try report(opf, nav, &.{
        .{ .name = "a.xhtml", .data = "<html" },
        .{ .name = "A.XHTML", .data = "x" },
        .{ .name = "bad:name", .data = "x" },
    });
    defer r.deinit();
    for ([_]validate.Rule{
        .required_metadata, .unique_identifier,  .modified_date,    .unknown_prefix,
        .property_value,    .fallback,           .duplicate_id,     .missing_resource,
        .remote_resource,   .spine,              .file_name,        .file_name_collision,
        .unlisted_file,     .document_malformed, .hyperlink_target, .property_undeclared,
        .property_unused,
    }) |rule| {
        testing.expect(r.has(rule)) catch |err| {
            std.debug.print("not found: {t}\n", .{rule});
            return err;
        };
    }
    try testing.expect(r.count(.@"error") > r.count(.warning));
}

test "collections follow their content model" {
    const good = good_opf[0..std.mem.indexOf(u8, good_opf, "</package>").?];
    const fine = try std.fmt.allocPrint(testing.allocator, "{s}<collection role='shelf http://example.org/r#x'><metadata xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:title>I</dc:title></metadata><collection role='shelf'><link href='nav.xhtml'/></collection><link href='nav.xhtml'/></collection></package>", .{good});
    defer testing.allocator.free(fine);
    var ok = try report(fine, good_nav, &.{});
    defer ok.deinit();
    try testing.expectEqual(0, ok.findings.len);
    for ([_][]const u8{
        "<collection><link href='nav.xhtml'/></collection>",
        "<collection role='a b!'><link href='nav.xhtml'/></collection>",
        "<collection role='index'/>",
        "<collection role='index'><link href='nav.xhtml'/><collection role='x'><link href='nav.xhtml'/></collection></collection>",
        "<collection role='index'><link href=''/></collection>",
        "<collection role='index'><metadata/><metadata/><link href='nav.xhtml'/></collection>",
        "<collection role='index'><link href='nav.xhtml'/><metadata/></collection>",
    }) |bad| {
        const opf = try std.fmt.allocPrint(testing.allocator, "{s}{s}</package>", .{ good, bad });
        defer testing.allocator.free(opf);
        var r = try report(opf, good_nav, &.{});
        defer r.deinit();
        testing.expect(r.has(.collection)) catch |err| {
            std.debug.print("not found: {s}\n", .{bad});
            return err;
        };
    }
}

test "the collection roles of the extension specifications" {
    const good = good_opf[0..std.mem.indexOf(u8, good_opf, "</package>").?];
    const fine = try std.fmt.allocPrint(testing.allocator, "{s}" ++
        "<collection role='index'><collection role='index-group'><link href='nav.xhtml#a'/></collection><link href='nav.xhtml'/></collection>" ++
        "<collection role='preview'><collection role='manifest'><link href='nav.xhtml'/></collection><link href='nav.xhtml#h'/></collection></package>", .{good});
    defer testing.allocator.free(fine);
    // An index collection leads to an index (Indexes 1.0 §3.1).
    const indexed = try std.mem.replaceOwned(u8, testing.allocator, good_nav, "</body>", "<section epub:type=\"index\"><ul><li>a</li></ul></section></body>");
    defer testing.allocator.free(indexed);
    var ok = try report(fine, indexed, &.{});
    defer ok.deinit();
    for (ok.findings) |f| std.debug.print("{f}\n", .{f});
    try testing.expectEqual(0, ok.findings.len);
    for ([_][]const u8{
        "<collection role='index'><collection role='other'><link href='nav.xhtml'/></collection></collection>",
        "<collection role='index-group'><link href='nav.xhtml'/></collection>",
        "<collection role='index'><collection role='index-group'><collection role='index-group'><link href='nav.xhtml'/></collection></collection></collection>",
        "<collection role='manifest'><link href='nav.xhtml'/></collection>",
        "<collection role='x'><collection role='manifest'><link href='nav.xhtml'/></collection><collection role='manifest'><link href='nav.xhtml'/></collection></collection>",
        "<collection role='x'><collection role='manifest'><link href='gone.css'/></collection></collection>",
        "<collection role='preview'><link href='nav.xhtml'/></collection>",
        "<collection role='preview'><collection role='manifest'><link href='nav.xhtml'/></collection><link href='nav.xhtml#epubcfi(/6/2)'/></collection>",
        "<collection role='preview'><collection role='manifest'><link href='nav.xhtml'/></collection><link href='elsewhere.xhtml'/></collection>",
        "<collection role='dictionary'><link href='nav.xhtml'/></collection>",
        "<collection role='dictionary'><collection role='x'><link href='nav.xhtml'/></collection><link href='nav.xhtml'/></collection>",
    }) |bad| {
        const opf = try std.fmt.allocPrint(testing.allocator, "{s}{s}</package>", .{ good, bad });
        defer testing.allocator.free(opf);
        var r = try report(opf, good_nav, &.{});
        defer r.deinit();
        testing.expect(r.has(.collection)) catch |err| {
            std.debug.print("not found: {s}\n", .{bad});
            return err;
        };
    }
}

test "META-INF files, remote and overlay faults" {
    const opf =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
        \\<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta><meta property="media:active-class">a b</meta></metadata>
        \\<manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav rendition:layout-pre-paginated"/>
        \\<item id="r" href="https://example.org/d.xhtml" media-type="application/xhtml+xml"/>
        \\<item id="f" href="https://example.org/f.woff" media-type="font/woff"/></manifest>
        \\<spine><itemref idref="n"/></spine></package>
    ;
    var r = try report(opf, good_nav, &.{.{ .name = "META-INF/signatures.xml", .data = container }});
    defer r.deinit();
    var remote: usize = 0;
    for (r.findings) |f| remote += @intFromBool(f.rule == .remote_resource);
    try testing.expectEqual(1, remote);
    for ([_]validate.Rule{ .container_file, .property_value, .media_overlay }) |rule| try testing.expect(r.has(rule));
}

test "unreadable input is a finding; findings are capped" {
    var r = try validate.validate(testing.allocator, "not a book", .{});
    defer r.deinit();
    try testing.expect(r.has(.unreadable));

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml'><body>");
    for (0..validate.max_findings + 5) |_| try body.appendSlice(testing.allocator, "<p id='x'/>");
    try body.appendSlice(testing.allocator, "</body></html>");
    var many = try report(good_opf, body.items, &.{});
    defer many.deinit();
    try testing.expectEqual(validate.max_findings, many.findings.len);
    try testing.expect(many.truncated);
    // The totals are not capped.
    try testing.expectEqual(validate.max_findings + 5, many.count(.@"error"));
}

test "the cap keeps errors in preference to warnings and counts past it" {
    // 1005 unlisted files (warnings) come before the one broken document.
    const gpa = testing.allocator;
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var specs: std.ArrayList(zip.TestZip.Spec) = .empty;
    defer specs.deinit(gpa);
    const extra = validate.max_findings + 5;
    for (0..extra) |i| {
        const name = try std.fmt.allocPrint(gpa, "u{d}.txt", .{i});
        try names.append(gpa, name);
        try specs.append(gpa, .{ .name = name, .data = "x" });
    }
    try specs.append(gpa, .{ .name = "a.xhtml", .data = "<html" });
    const opf = comptime good_opf[0..std.mem.indexOf(u8, good_opf, "</manifest>").?] ++
        "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/></manifest><spine><itemref idref='n'/><itemref idref='a'/></spine></package>";
    var r = try report(opf, good_nav, specs.items);
    defer r.deinit();
    try testing.expect(r.truncated);
    try testing.expectEqual(validate.max_findings, r.findings.len);
    try testing.expect(r.has(.document_malformed));
    try testing.expectEqual(1, r.count(.@"error"));
    try testing.expectEqual(extra, r.count(.warning));

    // Errors beyond the cap are counted, and push warnings out, not each other.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "<html xmlns='http://www.w3.org/1999/xhtml'><body>");
    for (0..extra) |_| try body.appendSlice(gpa, "<p id='x'/>");
    try body.appendSlice(gpa, "</body></html>");
    var flood = try report(good_opf, body.items, specs.items[0..extra]);
    defer flood.deinit();
    try testing.expect(flood.count(.@"error") >= extra - 1);
    try testing.expectEqual(extra, flood.count(.warning));
    try testing.expectEqual(validate.max_findings, flood.findings.len);
    for (flood.findings) |f| try testing.expect(f.rule == .duplicate_id);
}

/// The navigation document as `good_nav`, plus a page `a.xhtml` whose item and
/// neighbours are given.
fn page(comptime items: []const u8, comptime head: []const u8, comptime body: []const u8) [2][]const u8 {
    const opf = comptime good_opf[0..std.mem.indexOf(u8, good_opf, "</manifest>").?] ++
        "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/>" ++ items ++
        "</manifest><spine><itemref idref='n'/><itemref idref='a'/></spine></package>";
    const doc = "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>A</title>" ++ head ++ "</head><body>" ++ body ++ "</body></html>";
    return .{ opf, doc };
}

test "foreign resources need a fallback where they are shown" {
    const items = "<item id='x' href='i.xyz' media-type='image/x-y' fallback='j'/><item id='j' href='j.png' media-type='image/png'/>" ++
        "<item id='b' href='b.xyz' media-type='image/x-y'/><item id='s' href='s.foo' media-type='audio/x-foo'/>" ++
        "<item id='m' href='m.mp3' media-type='audio/mpeg'/><item id='v' href='v.bin' media-type='video/mp4'/>";
    const files = [_]zip.TestZip.Spec{
        .{ .name = "i.xyz", .data = "x" }, .{ .name = "j.png", .data = "\x89PNG" }, .{ .name = "b.xyz", .data = "x" },
        .{ .name = "s.foo", .data = "x" }, .{ .name = "m.mp3", .data = "x" },       .{ .name = "v.bin", .data = "x" },
    };
    // A manifest fallback, a second source, content inside an object, video.
    const fine = page(items, "", "<img src='i.xyz' alt=''/><audio><source src='s.foo'/><source src='m.mp3'/></audio>" ++
        "<object data='b.xyz'><p>No picture</p></object><video src='v.bin'/>");
    for ([_][]const u8{
        "<img src='b.xyz' alt=''/>",
        "<picture><img src='i.xyz' alt=''/></picture>",
        "<audio src='s.foo'>No sound</audio>",
        "<img src='data:image/x-y;base64,AAAA' alt=''/>",
        "<img src='v.bin' alt=''/>",
    }) |body| {
        const opf = page(items, "", "")[0];
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(testing.allocator);
        try doc.print(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>A</title></head><body>{s}</body></html>", .{body});
        var r = try report(opf, good_nav, &(files ++ [_]zip.TestZip.Spec{.{ .name = "a.xhtml", .data = doc.items }}));
        defer r.deinit();
        testing.expect(r.has(.foreign_resource)) catch |err| {
            std.debug.print("accepted: {s}\n", .{body});
            return err;
        };
    }
    var r = try report(fine[0], good_nav, &(files ++ [_]zip.TestZip.Spec{.{ .name = "a.xhtml", .data = fine[1] }}));
    defer r.deinit();
    for (r.findings) |f| std.debug.print("{f}\n", .{f});
    try testing.expectEqual(0, r.findings.len);
}

test "style, document type, language and fixed-layout faults" {
    const opf =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
        \\<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta><meta property="rendition:layout">pre-paginated</meta>
        \\<link rel="record" href="c.css"/></metadata>
        \\<manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        \\<item id="c" href="c.css" media-type="text/css"/></manifest>
        \\<spine><itemref idref="n"/></spine></package>
    ;
    const nav = "<?xml-stylesheet href='gone.css'?><!DOCTYPE html PUBLIC '-//W3C//DTD XHTML 1.1//EN' 'x.dtd' [<!ENTITY e SYSTEM 'e'>]>" ++
        "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops' lang='en' xml:lang='fr'>" ++
        "<head><title>T</title><meta name='viewport' content='width=600px, height=800'/><style>p { unicode-bidi: isolate }</style></head>" ++
        "<body><nav epub:type='toc'><ol><li><a href='nav.xhtml'>One</a></li></ol></nav></body></html>";
    var r = try report(opf, nav, &.{.{ .name = "c.css", .data = "@charset \"latin1\"; @media screen { p { direction: rtl } } p { src: url('') }" }});
    defer r.deinit();
    for ([_]validate.Rule{ .css, .doctype, .viewport, .property_value, .missing_resource, .bad_url }) |rule| {
        testing.expect(r.has(rule)) catch |err| {
            std.debug.print("not found: {t}\n", .{rule});
            return err;
        };
    }

    // A prolog that stops half way.
    for ([_][]const u8{ "<!DOCTYPE", "<!DOCTYPE a [", "<?xml-stylesheet", "<!--", "<?xml-stylesheet href=?><a/>" }) |broken| {
        var damaged = try report(opf, broken, &.{});
        damaged.deinit();
    }

    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = opf },
        .{ .name = "nav.xhtml", .data = nav },
        .{ .name = "c.css", .data = "p { direction: rtl }" },
    });
    defer testing.allocator.free(file);
    try testing.checkAllAllocationFailures(testing.allocator, run, .{file});
}

fn run(gpa: std.mem.Allocator, file: []const u8) !void {
    var r = try validate.validate(gpa, file, .{});
    r.deinit();
}

test "every allocation failure is clean" {
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = good_opf },
        .{ .name = "nav.xhtml", .data = good_nav },
    });
    defer testing.allocator.free(file);
    try testing.checkAllAllocationFailures(testing.allocator, run, .{file});
}

test "region-based navigation" {
    const opf =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
        \\<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>
        \\<manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        \\<item id="p" href="page.xhtml" media-type="application/xhtml+xml"/>
        \\<item id="d" href="data.xhtml" media-type="application/xhtml+xml" properties="data-nav"/></manifest>
        \\<spine><itemref idref="n"/><itemref idref="p" properties="rendition:layout-pre-paginated"/></spine></package>
    ;
    const page_ = "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>P</title><meta name='viewport' content='width=10,height=10'/></head><body><p id='r'>x</p></body></html>";
    const head = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><title>D</title></head><body>";
    const cases = [_]struct { []const u8, bool }{
        .{ "<nav epub:type='region-based'><ol><li><a href='page.xhtml#xywh=percent:5,5,15,15'></a><ol><li><a href='page.xhtml#xyr=50,50,25'></a></li></ol></li>" ++
            "<li><span><a href='page.xhtml#xyn=percent:0,50,50,0,100,50'></a><a href='page.xhtml#id=r'></a></span></li></ol></nav><nav epub:type='other'><p>y</p></nav>", true },
        .{ "<nav><ol/></nav>", false },
        .{ "<nav epub:type='region-based'><ol/><ol/></nav>", false },
        .{ "<nav epub:type='region-based'><ol><li/></ol></nav>", false },
        .{ "<nav epub:type='region-based'><ol><li><a></a></li></ol></nav>", false },
        .{ "<nav epub:type='region-based'><ol><li><span><a href='page.xhtml'></a></span></li></ol></nav>", false },
        .{ "<nav epub:type='region-based'><ol><li><a href='page.xhtml#xywh=1,2,3'></a></li></ol></nav>", false },
        .{ "<nav epub:type='region-based'><ol><li><a href='page.xhtml#xyn=1,2,3,4,5'></a></li></ol></nav>", false },
        .{ "<nav epub:type='region-based'><ol><li><a href='nav.xhtml'></a></li></ol></nav>", false },
    };
    for (cases) |case| {
        const data = try std.fmt.allocPrint(testing.allocator, "{s}{s}</body></html>", .{ head, case[0] });
        defer testing.allocator.free(data);
        var r = try report(opf, good_nav, &.{ .{ .name = "page.xhtml", .data = page_ }, .{ .name = "data.xhtml", .data = data } });
        defer r.deinit();
        testing.expectEqual(case[1], r.findings.len == 0) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            for (r.findings) |f| std.debug.print("{f}\n", .{f});
            return err;
        };
    }
}

const xhtml_open = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><title>T</title></head>";

/// A package with `metadata` added, `items` in the manifest and `collections`.
fn extensionOpf(gpa: std.mem.Allocator, metadata: []const u8, items: []const u8, collections: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa,
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
        \\<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta>{s}</metadata>
        \\<manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{s}</manifest>
        \\<spine><itemref idref="n"/></spine>{s}</package>
    , .{ metadata, items, collections });
}

/// How many findings of the extension rules the publication has.
fn extensionFindings(metadata: []const u8, items: []const u8, collections: []const u8, files: []const zip.TestZip.Spec) !usize {
    const opf = try extensionOpf(testing.allocator, metadata, items, collections);
    defer testing.allocator.free(opf);
    var r = try report(opf, good_nav, files);
    defer r.deinit();
    var n: usize = 0;
    for (r.findings) |f| {
        if (f.rule == .extension) n += 1;
    }
    return n;
}

test "indexes: only a publication that says it is one is held to the rules" {
    const item = "<item id='x' href='x.xhtml' media-type='application/xhtml+xml' properties='index'/>";
    const plain = "<item id='x' href='x.xhtml' media-type='application/xhtml+xml'/>";
    const good = xhtml_open ++ "<body epub:type='index'><section epub:type='index-headnotes'><ul><li>a</li></ul></section><section epub:type='index-group'><h2>A</h2><ul><li>a</li></ul></section></body></html>";
    const empty = xhtml_open ++ "<body epub:type='index'><h2>Index</h2></body></html>";
    const mixed = xhtml_open ++ "<body><section epub:type='index'><section epub:type='index-group'><ul/><ul/></section><ul/></section></body></html>";
    try testing.expectEqual(0, try extensionFindings("", item, "", &.{.{ .name = "x.xhtml", .data = good }}));
    try testing.expectEqual(1, try extensionFindings("", item, "", &.{.{ .name = "x.xhtml", .data = empty }}));
    try testing.expectEqual(2, try extensionFindings("", item, "", &.{.{ .name = "x.xhtml", .data = mixed }}));
    // Every document of an index collection is part of the index.
    const both = "<collection role='index'><link href='x.xhtml'/><link href='y.xhtml'/></collection>";
    try testing.expectEqual(1, try extensionFindings("", plain ++ "<item id='y' href='y.xhtml' media-type='application/xhtml+xml'/>", both, &.{ .{ .name = "x.xhtml", .data = good }, .{ .name = "y.xhtml", .data = xhtml_open ++ "<body/></html>" } }));
    // A marked index in an ordinary book is not looked at.
    try testing.expectEqual(0, try extensionFindings("", plain, "", &.{.{ .name = "x.xhtml", .data = empty }}));
    // A whole publication, or a collection, that holds no index.
    const none = xhtml_open ++ "<body><p/></body></html>";
    try testing.expectEqual(1, try extensionFindings("<dc:type>index</dc:type>", plain, "", &.{.{ .name = "x.xhtml", .data = none }}));
    try testing.expectEqual(1, try extensionFindings("", plain, "<collection role='index'><link href='x.xhtml'/></collection>", &.{.{ .name = "x.xhtml", .data = none }}));
}

const dictionary_metadata = "<dc:type>dictionary</dc:type><meta property='source-language'>en</meta><meta property='target-language'>fr</meta>";
const dictionary_items = "<item id='x' href='x.xhtml' media-type='application/xhtml+xml'/><item id='k' href='k.xml' media-type='application/vnd.epub.search-key-map+xml' properties='dictionary search-key-map'/>";
const dictionary_page = xhtml_open ++ "<body epub:type='dictionary'><article id='cat'><dfn>cat</dfn></article></body></html>";
const good_map = "<search-key-map xmlns='http://www.idpf.org/2007/ops' xml:lang='en'><search-key-group href='x.xhtml#cat'><match><value value='cat'/></match><match value='cats' href='x.xhtml#cat'/></search-key-group></search-key-map>";

fn dictionaryFindings(metadata: []const u8, chapter: []const u8, map: []const u8) !usize {
    return extensionFindings(metadata, dictionary_items, "", &.{ .{ .name = "x.xhtml", .data = chapter }, .{ .name = "k.xml", .data = map } });
}

test "dictionaries and their search key maps" {
    try testing.expectEqual(0, try dictionaryFindings(dictionary_metadata, dictionary_page, good_map));
    // No dc:type is only a warning; no languages.
    try testing.expectEqual(0, try dictionaryFindings("", dictionary_page, good_map));
    try testing.expectEqual(2, try dictionaryFindings("<dc:type>dictionary</dc:type>", dictionary_page, good_map));
    // No article; no dictionary at all.
    try testing.expectEqual(1, try dictionaryFindings(dictionary_metadata, xhtml_open ++ "<body epub:type='dictionary'><p id='cat'/></body></html>", good_map));
    try testing.expectEqual(1, try dictionaryFindings(dictionary_metadata, xhtml_open ++ "<body><p id='cat'/></body></html>", good_map));
    const open = "<search-key-map xmlns='http://www.idpf.org/2007/ops' xml:lang='en'>";
    for ([_][]const u8{
        "<other/>",
        open ++ "</search-key-map>",
        "<search-key-map xmlns='http://www.idpf.org/2007/ops'><search-key-group href='x.xhtml'><match value='a'/></search-key-group></search-key-map>",
        open ++ "<search-key-group><match value='a'/></search-key-group></search-key-map>",
        open ++ "<search-key-group href='x.xhtml'/></search-key-map>",
        open ++ "<search-key-group href='x.xhtml'><match/></search-key-group></search-key-map>",
        open ++ "<search-key-group href='x.xhtml'><match><value/></match></search-key-group></search-key-map>",
        open ++ "<search-key-group href='k.xml'><match value='a'/></search-key-group></search-key-map>",
        open ++ "<search-key-group href='http://example.org/'><match value='a'/></search-key-group></search-key-map>",
    }) |map| {
        testing.expect(try dictionaryFindings(dictionary_metadata, dictionary_page, map) != 0) catch |err| {
            std.debug.print("accepted: {s}\n", .{map});
            return err;
        };
    }
    // Not XML: reported, not as a fault of this kind.
    try testing.expectEqual(0, try dictionaryFindings(dictionary_metadata, dictionary_page, "<search-key-map"));
}

test "a preview does not take its source's identifier" {
    try testing.expectEqual(1, try extensionFindings("<dc:type>preview</dc:type><dc:source>i</dc:source>", "", "", &.{}));
    try testing.expectEqual(0, try extensionFindings("<dc:type>preview</dc:type><dc:source>j</dc:source>", "", "", &.{}));
}

test "a region-based nav outside the data navigation document holds one list" {
    const unlisted = xhtml_open ++ "<body><nav epub:type='region-based'/></body></html>";
    const opf = try extensionOpf(testing.allocator, "", "<item id='x' href='x.xhtml' media-type='application/xhtml+xml'/>", "");
    defer testing.allocator.free(opf);
    var r = try report(opf, good_nav, &.{.{ .name = "x.xhtml", .data = unlisted }});
    defer r.deinit();
    try testing.expect(r.has(.navigation_document));
}

const two_packages = "<container version='1.0' xmlns='urn:oasis:names:tc:opendocument:xmlns:container' xmlns:rendition='http://www.idpf.org/2013/rendition'><rootfiles><rootfile full-path='p.opf' media-type='application/oebps-package+xml'/><rootfile full-path='q.opf' media-type='application/oebps-package+xml' {s}/></rootfiles>{s}</container>";
const mapping_link = "<links><link href='m.xhtml' rel='mapping' media-type='application/xhtml+xml'/></links>";
const mapping_head = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><meta name='epub.multiple.renditions.version' content='1.0'/></head><body>";
const mapping = mapping_head ++ "<nav epub:type='resource-map'><ul><li><a href='p.opf'/></li><li><a href='q.opf'/></li></ul></nav></body></html>";
const shared_metadata = "<metadata xmlns='http://www.idpf.org/2013/metadata' xmlns:dc='http://purl.org/dc/elements/1.1/' unique-identifier='u'><dc:identifier id='u'>i</dc:identifier><meta property='dcterms:modified'>2026-01-01T00:00:00Z</meta></metadata>";

fn renditionArchive(attributes: []const u8, links: []const u8, map: []const u8, metadata: []const u8) ![]u8 {
    var buffer: [2048]u8 = undefined;
    const containers = try std.fmt.bufPrint(&buffer, two_packages, .{ attributes, links });
    return zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = containers },
        .{ .name = "META-INF/metadata.xml", .data = metadata },
        .{ .name = "p.opf", .data = good_opf },
        .{ .name = "q.opf", .data = good_opf },
        .{ .name = "nav.xhtml", .data = good_nav },
        .{ .name = "m.xhtml", .data = map },
    });
}

/// What the validator finds in a multiple-rendition book.
fn renditionReport(attributes: []const u8, links: []const u8, map: []const u8, metadata: []const u8) !validate.Report {
    const file = try renditionArchive(attributes, links, map, metadata);
    defer testing.allocator.free(file);
    return validate.validate(testing.allocator, file, .{});
}

/// Whether the book has a finding of exactly `rule`.
fn renditionHas(attributes: []const u8, links: []const u8, map: []const u8, metadata: []const u8, rule: validate.Rule) !bool {
    var r = try renditionReport(attributes, links, map, metadata);
    defer r.deinit();
    return r.has(rule);
}

/// Whether the book has no finding at all.
fn renditionClean(attributes: []const u8, links: []const u8, map: []const u8, metadata: []const u8) !bool {
    var r = try renditionReport(attributes, links, map, metadata);
    defer r.deinit();
    for (r.findings) |f| std.debug.print("{f}\n", .{f});
    return r.findings.len == 0;
}

test "multiple renditions: selection attributes, mapping document and metadata.xml" {
    const media = "rendition:media='(min-width: 1920px)' rendition:layout='reflowable' rendition:language='fr' rendition:accessMode='textual'";
    try testing.expect(try renditionClean(media, mapping_link, mapping, shared_metadata));
    // Two rootfiles that claim nothing are held to nothing.
    try testing.expect(try renditionClean("", "", mapping, "<metadata/>"));
    for ([_][]const u8{ "rendition:media='screen'", "rendition:layout='x'", "rendition:language=''", "rendition:accessMode='smell'" }) |attributes| {
        testing.expect(try renditionHas(attributes, "", mapping, shared_metadata, .multiple_renditions)) catch |err| {
            std.debug.print("accepted: {s}\n", .{attributes});
            return err;
        };
    }
    const links = [_]struct { []const u8, validate.Rule }{
        .{ "<links><link href='gone.xhtml' rel='mapping' media-type='application/xhtml+xml'/></links>", .missing_resource },
        .{ "<links><link href='m.xhtml' rel='mapping' media-type='text/html'/></links>", .multiple_renditions },
        .{ "<links><link href='m.xhtml' rel='mapping' media-type='application/xhtml+xml'/><link href='m.xhtml' rel='mapping' media-type='application/xhtml+xml'/></links>", .multiple_renditions },
    };
    for (links) |case| {
        testing.expect(try renditionHas("", case[0], mapping, shared_metadata, case[1])) catch |err| {
            std.debug.print("accepted: {s}\n", .{case[0]});
            return err;
        };
    }
    const maps = [_]struct { []const u8, validate.Rule }{
        .{ "<html", .document_malformed },
        .{ "<html xmlns='http://www.w3.org/1999/xhtml'><head/><body/></html>", .multiple_renditions },
        .{ mapping_head ++ "<nav/></body></html>", .multiple_renditions },
        .{ mapping_head ++ "<nav epub:type='resource-map'><ol/></nav></body></html>", .multiple_renditions },
        .{ mapping_head ++ "<nav epub:type='resource-map'><ul><li><a href='p.opf'/></li></ul></nav></body></html>", .multiple_renditions },
        .{ mapping_head ++ "<nav epub:type='resource-map'><ul><li><a href='p.opf'>t</a></li><li/></ul></nav></body></html>", .multiple_renditions },
    };
    for (maps) |case| {
        testing.expect(try renditionHas("", mapping_link, case[0], shared_metadata, case[1])) catch |err| {
            std.debug.print("accepted: {s}\n", .{case[0]});
            return err;
        };
    }
    for ([_][]const u8{ "<other/>", "<metadata xmlns='http://www.idpf.org/2013/metadata'/>" }) |metadata| {
        try testing.expect(try renditionHas("", mapping_link, mapping, metadata, .multiple_renditions));
    }
    // A metadata.xml without the one modification date.
    try testing.expect(try renditionHas("", mapping_link, mapping, "<metadata xmlns='http://www.idpf.org/2013/metadata'/>", .modified_date));
}

fn validateOnly(gpa: std.mem.Allocator, file: []const u8) !void {
    var r = try validate.validate(gpa, file, .{});
    defer r.deinit();
}

test "extension rules survive allocation failure" {
    const gpa = testing.allocator;
    const renditions = try renditionArchive("rendition:layout='reflowable'", mapping_link, mapping, shared_metadata);
    defer gpa.free(renditions);
    try testing.checkAllAllocationFailures(gpa, validateOnly, .{renditions});

    const opf = try extensionOpf(gpa, dictionary_metadata, dictionary_items ++ "<item id='y' href='y.xhtml' media-type='application/xhtml+xml' properties='index'/>", "<collection role='index'><link href='y.xhtml'/></collection>");
    defer gpa.free(opf);
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = opf },
        .{ .name = "nav.xhtml", .data = good_nav },
        .{ .name = "x.xhtml", .data = dictionary_page },
        .{ .name = "y.xhtml", .data = xhtml_open ++ "<body epub:type='index'><ul/></body></html>" },
        .{ .name = "k.xml", .data = good_map },
    });
    defer gpa.free(file);
    try testing.checkAllAllocationFailures(gpa, validateOnly, .{file});
}

test "collection links are relative to the package document's folder" {
    const opf = try extensionOpf(testing.allocator, "", "", "<collection role='preview'><collection role='manifest'><link href='nav.xhtml'/></collection><link href='nav.xhtml'/></collection>");
    defer testing.allocator.free(opf);
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = "<container version='1.0' xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='EPUB/p.opf' media-type='application/oebps-package+xml'/></rootfiles></container>" },
        .{ .name = "EPUB/p.opf", .data = opf },
        .{ .name = "EPUB/nav.xhtml", .data = good_nav },
    });
    defer testing.allocator.free(file);
    var r = try validate.validate(testing.allocator, file, .{});
    defer r.deinit();
    for (r.findings) |f| std.debug.print("{f}\n", .{f});
    try testing.expectEqual(0, r.findings.len);
}

fn countRule(r: validate.Report, rule: validate.Rule) usize {
    var n: usize = 0;
    for (r.findings) |f| n += @intFromBool(f.rule == rule);
    return n;
}

const epub2_opf =
    \\<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="u">
    \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language></metadata>
    \\<manifest><item id="ncx" href="t.ncx" media-type="application/x-dtbncx+xml"/><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest>
    \\<spine toc="ncx"><itemref idref="c"/></spine></package>
;
const epub2_page = "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>C</title></head><body><h1 id='h'>x</h1></body></html>";

fn ncxWith(uid: []const u8, extra: []const u8, point: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator,
        \\<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><head><meta name="dtb:uid" content="{s}"/></head>
        \\<docTitle><text>T</text></docTitle><navMap>{s}</navMap>{s}</ncx>
    , .{ uid, point, extra });
}

fn epub2Report(ncx: []const u8) !validate.Report {
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = epub2_opf },
        .{ .name = "t.ncx", .data = ncx },
        .{ .name = "c.xhtml", .data = epub2_page },
    });
    defer testing.allocator.free(file);
    return validate.validate(testing.allocator, file, .{});
}

const good_point = "<navPoint id='n1' playOrder='1'><navLabel><text>One</text></navLabel><content src='c.xhtml#h'/></navPoint>";

test "an EPUB 2 package and its NCX" {
    const good = try ncxWith("i", "", good_point);
    defer testing.allocator.free(good);
    var ok = try epub2Report(good);
    defer ok.deinit();
    for (ok.findings) |f| std.debug.print("{f}\n", .{f});
    try testing.expectEqual(0, ok.findings.len);

    const cases = [_]struct { uid: []const u8 = "i", extra: []const u8 = "", point: []const u8 = good_point, rule: validate.Rule = .ncx, what: []const u8 }{
        .{ .uid = "other", .what = "dtb:uid differs" },
        .{ .point = good_point ++ good_point, .rule = .duplicate_id, .what = "duplicate id" },
        .{ .point = "<navPoint id='1n'><navLabel><text>One</text></navLabel><content src='c.xhtml#h'/></navPoint>", .what = "id is not an XML name" },
        .{ .extra = "<pageList><pageTarget id='pt' type='bogus'><navLabel><text>1</text></navLabel><content src='c.xhtml#h'/></pageTarget></pageList>", .what = "pageTarget type" },
        .{ .point = "<navPoint id='n1'><navLabel><text>One</text></navLabel><content src='http://example.org/x'/></navPoint>", .what = "remote content" },
        .{ .point = "<navPoint id='n1'><navLabel><text>One</text></navLabel><content src='gone.xhtml'/></navPoint>", .rule = .missing_resource, .what = "missing target" },
        .{ .point = "<navPoint id='n1'><navLabel><text>One</text></navLabel><content src='c.xhtml#nowhere'/></navPoint>", .rule = .missing_fragment, .what = "missing fragment" },
    };
    for (cases) |case| {
        const ncx = try ncxWith(case.uid, case.extra, case.point);
        defer testing.allocator.free(ncx);
        var r = try epub2Report(ncx);
        defer r.deinit();
        testing.expectEqual(1, countRule(r, case.rule)) catch |err| {
            std.debug.print("{s}\n", .{case.what});
            for (r.findings) |f| std.debug.print("{f}\n", .{f});
            return err;
        };
    }
}

test "the formats other than EPUB are checked by what reading them turns up" {
    const gpa = testing.allocator;
    // FictionBook: a title is expected.
    const fb2 = "<?xml version='1.0'?><FictionBook xmlns='http://www.gribuser.ru/xml/fictionbook/2.0'><description><title-info>{s}<lang>en</lang></title-info></description><body><section><p>x</p></section></body></FictionBook>";
    const titled = try std.fmt.allocPrint(gpa, fb2, .{"<book-title>T</book-title>"});
    defer gpa.free(titled);
    var ok = try validate.validate(gpa, titled, .{});
    defer ok.deinit();
    try testing.expectEqual(.fb2, ok.format);
    try testing.expectEqual(0, ok.findings.len);
    const untitled = try std.fmt.allocPrint(gpa, fb2, .{""});
    defer gpa.free(untitled);
    var bad = try validate.validate(gpa, untitled, .{});
    defer bad.deinit();
    try testing.expectEqual(.fb2, bad.format);
    try testing.expectEqual(1, bad.findings.len);
    try testing.expectEqual(.required_metadata, bad.findings[0].rule);

    // A comic need not say anything about itself.
    const comic = try zip.testArchive(&.{ .{ .name = "p1.png", .data = "x" }, .{ .name = "p2.png", .data = "x" } });
    defer gpa.free(comic);
    var c = try validate.validate(gpa, comic, .{});
    defer c.deinit();
    try testing.expectEqual(.cbz, c.format);
    try testing.expectEqual(0, c.findings.len);

    // DAISY 2.02: a table of contents entry that leads nowhere.
    const daisy = try zip.testArchive(&.{
        .{ .name = "b/ncc.html", .data = "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>Talking</title></head><body>" ++
            "<h1><a href='1.smil#a'>One</a></h1><h1><a href='gone.smil#d'>Lost</a></h1></body></html>" },
        .{ .name = "b/1.smil", .data = "<smil><body><seq><par><text src='text.html#a'/></par></seq></body></smil>" },
        .{ .name = "b/text.html", .data = "<html/>" },
    });
    defer gpa.free(daisy);
    var d = try validate.validate(gpa, daisy, .{});
    defer d.deinit();
    try testing.expectEqual(.daisy_2_02, d.format);
    try testing.expectEqual(1, countRule(d, .missing_resource));
    try testing.expectEqual(1, d.findings.len);
    try testing.expectEqualStrings("Lost", d.findings[0].detail);

    // Anything that cannot be opened is not silent.
    var junk = try validate.validate(gpa, "BOOKMOBI is not here", .{});
    defer junk.deinit();
    try testing.expect(junk.has(.unreadable));
    try testing.expectEqual(1, junk.count(.@"error"));
}

fn overlayReport(audio_item: []const u8, audio_file: []const zip.TestZip.Spec, clip: []const u8) !validate.Report {
    const head = comptime good_opf[0..std.mem.indexOf(u8, good_opf, "</metadata>").?] ++
        "<meta property='media:duration'>0:00:01</meta><meta property='media:duration' refines='#o'>0:00:01</meta></metadata>";
    const items = "<manifest><item id='n' href='nav.xhtml' media-type='application/xhtml+xml' properties='nav' media-overlay='o'/>" ++
        "<item id='o' href='o.smil' media-type='application/smil+xml'/>";
    const text = try std.fmt.allocPrint(testing.allocator, "{s}{s}{s}</manifest><spine><itemref idref='n'/></spine></package>", .{ head, items, audio_item });
    defer testing.allocator.free(text);
    const smil = try std.fmt.allocPrint(testing.allocator, "<smil xmlns='http://www.w3.org/ns/SMIL' xmlns:epub='http://www.idpf.org/2007/ops' version='3.0'><body><seq epub:textref='nav.xhtml'><par><text src='nav.xhtml#h'/>{s}</par></seq></body></smil>", .{clip});
    defer testing.allocator.free(smil);
    var specs: std.ArrayList(zip.TestZip.Spec) = .empty;
    defer specs.deinit(testing.allocator);
    try specs.append(testing.allocator, .{ .name = "o.smil", .data = smil });
    try specs.appendSlice(testing.allocator, audio_file);
    return report(text, good_nav, specs.items);
}

test "media overlay audio: listed, present and a core type" {
    const mp3 = "<item id='a' href='a.mp3' media-type='audio/mpeg'/>";
    const clip = "<audio src='a.mp3' clipBegin='0s' clipEnd='1s'/>";
    var ok = try overlayReport(mp3, &.{.{ .name = "a.mp3", .data = "ID3" }}, clip);
    defer ok.deinit();
    for (ok.findings) |f| std.debug.print("{f}\n", .{f});
    try testing.expectEqual(0, ok.findings.len);

    // VAL-5: in the container but not in the manifest.
    var unlisted = try overlayReport("", &.{.{ .name = "a.mp3", .data = "ID3" }}, clip);
    defer unlisted.deinit();
    try testing.expectEqual(1, countRule(unlisted, .undeclared_resource));
    // Not in the container at all: the manifest item and the clip both say so.
    var gone = try overlayReport(mp3, &.{}, clip);
    defer gone.deinit();
    try testing.expectEqual(2, countRule(gone, .missing_resource));
    // A clip that ends before it begins.
    var backwards = try overlayReport(mp3, &.{.{ .name = "a.mp3", .data = "ID3" }}, "<audio src='a.mp3' clipBegin='2s' clipEnd='1s'/>");
    defer backwards.deinit();
    try testing.expectEqual(1, countRule(backwards, .media_overlay));
    // Audio of a type that is not a core media type.
    var foreign = try overlayReport("<item id='a' href='a.mp3' media-type='audio/x-foo'/>", &.{.{ .name = "a.mp3", .data = "ID3" }}, clip);
    defer foreign.deinit();
    try testing.expectEqual(1, countRule(foreign, .media_overlay));
}

test "refines may name any element of the package document" {
    const opf =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u" id="pk">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
        \\<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta>{s}</metadata>
        \\<manifest id="mf"><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest>
        \\<spine id="sp"><itemref idref="n"/></spine><collection id="co" role="x"><link href="nav.xhtml"/></collection></package>
    ;
    for ([_][]const u8{ "pk", "mf", "sp", "co" }) |id| {
        const meta = try std.fmt.allocPrint(testing.allocator, "<meta property='dcterms:source' refines='#{s}'>x</meta>", .{id});
        defer testing.allocator.free(meta);
        const text = try std.fmt.allocPrint(testing.allocator, opf, .{meta});
        defer testing.allocator.free(text);
        var r = try report(text, good_nav, &.{});
        defer r.deinit();
        testing.expectEqual(0, countRule(r, .missing_fragment)) catch |err| {
            std.debug.print("refines #{s}\n", .{id});
            return err;
        };
    }
    const text = try std.fmt.allocPrint(testing.allocator, opf, .{"<meta property='dcterms:source' refines='#nowhere'>x</meta>"});
    defer testing.allocator.free(text);
    var r = try report(text, good_nav, &.{});
    defer r.deinit();
    try testing.expectEqual(1, countRule(r, .missing_fragment));
}

test "a question mark in a fragment is not a query" {
    const nav = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><title>T</title></head><body><nav epub:type='toc'><ol><li><a href='{s}'>One</a></li></ol></nav><h1 id='a?b'>One</h1><h2 id='h'>x</h2></body></html>";
    for ([_]struct { []const u8, usize }{ .{ "nav.xhtml#a?b", 0 }, .{ "nav.xhtml?x#h", 1 } }) |case| {
        const text = try std.fmt.allocPrint(testing.allocator, nav, .{case[0]});
        defer testing.allocator.free(text);
        var r = try report(good_opf, text, &.{});
        defer r.deinit();
        testing.expectEqual(case[1], countRule(r, .bad_url)) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            for (r.findings) |f| std.debug.print("{f}\n", .{f});
            return err;
        };
    }
}

test "page lists and landmarks are held to the rules of the contents" {
    const base = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><title>T</title></head><body><nav epub:type='toc'><ol><li><a href='nav.xhtml#h'>One</a></li></ol></nav>{s}<h1 id='h'>One</h1></body></html>";
    const cases = [_]struct { []const u8, usize }{
        .{ "", 0 },
        .{ "<nav epub:type='page-list'><ol><li><a href='nav.xhtml#h'>1</a></li></ol></nav>", 0 },
        .{ "<nav epub:type='landmarks'><ol><li><a epub:type='bodymatter' href='nav.xhtml#h'>Start</a></li></ol></nav>", 0 },
        .{ "<nav epub:type='landmarks'><ol><li><a epub:type='toc' href='#h'>Contents</a></li></ol></nav>", 0 },
        .{ "<nav epub:type='page-list'><ol><li><a href='nav.xhtml#h'></a></li></ol></nav>", 1 },
        .{ "<nav epub:type='landmarks'><ol><li><a epub:type='bodymatter' href='nav.xhtml#h'></a></li></ol></nav>", 1 },
        .{ "<nav epub:type='landmarks'><ol><li><a href='nav.xhtml#h'>Start</a></li></ol></nav>", 1 },
    };
    for (cases) |case| {
        const text = try std.fmt.allocPrint(testing.allocator, base, .{case[0]});
        defer testing.allocator.free(text);
        var r = try report(good_opf, text, &.{});
        defer r.deinit();
        testing.expectEqual(case[1], countRule(r, .navigation_document)) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            for (r.findings) |f| std.debug.print("{f}\n", .{f});
            return err;
        };
    }
}

test "an external entity is found however its words are spaced" {
    const head = "<!DOCTYPE html [{s}]><html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><title>T</title></head><body><nav epub:type='toc'><ol><li><a href='nav.xhtml#h'>One</a></li></ol></nav><h1 id='h'>One</h1></body></html>";
    for ([_]struct { []const u8, usize }{
        .{ "<!ENTITY e 'plain'>", 0 },
        .{ "<!ENTITY e \"has SYSTEM inside\">", 0 },
        .{ "<!ENTITY e SYSTEM 'x'>", 1 },
        .{ "<!ENTITY e\nSYSTEM 'x'>", 1 },
        .{ "<!ENTITY\te\r\n PUBLIC 'p' 'x'>", 1 },
        .{ "<!ENTITY % e\nSYSTEM\"x\">", 1 },
    }) |case| {
        const text = try std.fmt.allocPrint(testing.allocator, head, .{case[0]});
        defer testing.allocator.free(text);
        var r = try report(good_opf, text, &.{});
        defer r.deinit();
        testing.expectEqual(case[1], countRule(r, .doctype)) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
    }
}

test "region links of a large data navigation document are looked up, not searched for" {
    // 20,000 links into a fixed-layout page; searching the references for each
    // link took minutes (the audit's 190,000 links took 49 s).
    const opf =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="u">i</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
        \\<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>
        \\<manifest><item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        \\<item id="p" href="page.xhtml" media-type="application/xhtml+xml"/>
        \\<item id="d" href="data.xhtml" media-type="application/xhtml+xml" properties="data-nav"/></manifest>
        \\<spine><itemref idref="n"/><itemref idref="p" properties="rendition:layout-pre-paginated"/></spine></package>
    ;
    const page_ = "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>P</title><meta name='viewport' content='width=10,height=10'/></head><body><p id='r'>x</p></body></html>";
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><head><title>D</title></head><body><nav epub:type='region-based'><ol>");
    for (0..20_000) |i| try data.print(testing.allocator, "<li><a href='page.xhtml#xywh=percent:{d},5,15,15'></a></li>", .{i % 90});
    try data.appendSlice(testing.allocator, "</ol></nav></body></html>");
    var r = try report(opf, good_nav, &.{ .{ .name = "page.xhtml", .data = page_ }, .{ .name = "data.xhtml", .data = data.items } });
    defer r.deinit();
    for (r.findings[0..@min(r.findings.len, 5)]) |f| std.debug.print("{f}\n", .{f});
    try testing.expectEqual(0, r.findings.len);
}

fn foreignInPage(body: []const u8) !usize {
    const opf = try extensionOpf(testing.allocator, "", "<item id='x' href='x.xhtml' media-type='application/xhtml+xml'/>", "");
    defer testing.allocator.free(opf);
    const doc = try std.fmt.allocPrint(testing.allocator, "{s}<body>{s}</body></html>", .{ xhtml_open, body });
    defer testing.allocator.free(doc);
    var r = try report(opf, good_nav, &.{.{ .name = "x.xhtml", .data = doc }});
    defer r.deinit();
    return countRule(r, .foreign_resource);
}

test "audio in data URLs: codecs in any spelling" {
    try testing.expectEqual(0, try foreignInPage("<audio src='data:audio/ogg;codecs=opus;base64,AAAA'/>"));
    try testing.expectEqual(0, try foreignInPage("<audio src='data:audio/ogg;codecs=opus,AAAA'/>"));
    try testing.expectEqual(0, try foreignInPage("<audio src=\"data:audio/ogg;codecs=&quot;opus&quot;,AAAA\"/>"));
    try testing.expectEqual(0, try foreignInPage("<audio src='data:audio/mpeg;base64,AAAA'/>"));
    try testing.expectEqual(1, try foreignInPage("<audio src='data:audio/ogg;codecs=vorbis,AAAA'/>"));
    try testing.expectEqual(1, try foreignInPage("<audio src='data:audio/ogg;base64,AAAA'/>"));
}
