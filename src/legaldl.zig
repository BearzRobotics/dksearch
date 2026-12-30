//! Fetching public legal collections from the people who publish them, when the owner asks (`dksearch download`,
//! docs/decisions/0089). Nothing is bundled and nothing is fetched otherwise.
//!
//! What is here is what dksearch can read: the U.S. Code (`statutes`), the Michigan Compiled Laws (`statutes`) and the
//! Caselaw Access Project (`caselaw`). A file is written under `NAME.part`, resumed if a run is stopped, checked and
//! then renamed. A file that is already complete, by the size the server gives, is left alone.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const connector = @import("connector.zig");
const kiwix = @import("kiwix.zig");
const usuarium = @import("usuarium.zig");

const have_http = build_options.crawler;
const http = std.http;
const cabundle = if (have_http) @import("connectors/crawl/cabundle.zig") else struct {};

pub const Error = error{ NotAvailable, BadAddress, Network, Refused, Incomplete, NotTheFile, DiskFull, Io, Cancelled, OutOfMemory };

pub const Collection = struct {
    name: []const u8,
    title: []const u8,
    publisher: []const u8,
    /// The terms, as the publisher states them. Shown before anything is fetched.
    licence: []const u8,
    /// The kind of source that reads what is fetched, and the folder under `--dir` it goes in.
    kind: []const u8,
    folder: []const u8,
    /// The listing that says which files exist.
    listing: []const u8,
    /// The shortest time between two requests, where the publisher asks for one.
    pause_ms: u32 = 250,
    /// Searched work by work (`librarydl`), with choices the Settings pages do not ask for.
    command_line_only: bool = false,
};

pub const collections = [_]Collection{
    .{
        .name = "uscode",
        .title = "United States Code (all titles, USLM XML)",
        .publisher = "Office of the Law Revision Counsel, U.S. House of Representatives",
        .licence = "A work of the U.S. government: not subject to copyright in the United States (17 U.S.C. § 105).",
        .kind = "statutes",
        .folder = "uscode",
        .listing = "https://uscode.house.gov/download.html",
    },
    .{
        .name = "michigan-laws",
        .title = "Michigan Compiled Laws (XML, one file a chapter)",
        .publisher = "Michigan Legislature",
        .licence = "Published by the Legislature, which asks automated readers for at most one request a second. Its site carries its own notices; read them before republishing.",
        .kind = "statutes",
        .folder = "michigan-laws",
        .listing = "https://legislature.mi.gov/documents/mcl/",
        .pause_ms = 1100,
    },
    .{
        .name = "michigan-court-rules",
        .title = "Michigan Court Rules (one PDF of every chapter)",
        .publisher = "Michigan Courts (Michigan Supreme Court)",
        .licence = "Published by the courts at courts.michigan.gov; read the site's notices before republishing.",
        .kind = "statutes",
        .folder = "michigan-court-rules",
        // The rules are one file at an address that stays; there is no listing to read.
        .listing = "https://www.courts.michigan.gov/siteassets/rules-instructions-administrative-orders/michigan-court-rules/michigan-court-rules.pdf",
    },
    .{
        .name = "ecfr",
        .title = "Code of Federal Regulations (eCFR, XML, one file a title)",
        .publisher = "U.S. Government Publishing Office (GovInfo)",
        .licence = "A work of the U.S. government: not subject to copyright in the United States (17 U.S.C. § 105).",
        .kind = "statutes",
        .folder = "govinfo/ECFR",
        .listing = "https://www.govinfo.gov/bulkdata/xml/ECFR",
        .pause_ms = 500,
    },
    .{
        .name = "statutes-at-large",
        .title = "Statutes at Large (XML, one file a volume)",
        .publisher = "U.S. Government Publishing Office (GovInfo)",
        .licence = "A work of the U.S. government: not subject to copyright in the United States (17 U.S.C. § 105).",
        .kind = "statutes",
        .folder = "govinfo/STATUTE",
        .listing = "https://www.govinfo.gov/bulkdata/xml/STATUTE",
        .pause_ms = 500,
    },
    .{
        .name = "public-laws",
        .title = "Public and Private Laws (zip of XML, one a Congress)",
        .publisher = "U.S. Government Publishing Office (GovInfo)",
        .licence = "A work of the U.S. government: not subject to copyright in the United States (17 U.S.C. § 105).",
        .kind = "statutes",
        .folder = "govinfo/PLAW",
        .listing = "https://www.govinfo.gov/bulkdata/xml/PLAW",
        .pause_ms = 500,
    },
    .{
        .name = "caselaw",
        .title = "Caselaw Access Project (court decisions, by reporter)",
        .publisher = "Library Innovation Lab, Harvard Law School",
        .licence = "Published for free use at static.case.law; see the terms there.",
        .kind = "caselaw",
        .folder = "caselaw",
        .listing = "https://static.case.law/",
    },
    .{
        .name = "church-texts",
        .title = "Church texts: Fathers, councils, catechisms, canon law, liturgy, saints (editions to 1930)",
        .publisher = "Internet Archive, CCEL, Project Gutenberg and Wikimedia Commons",
        .licence = "Historic editions dated 1930 or earlier; CCEL's electronic editions are for personal, educational or non-profit use. Rights differ by country: check before passing copies on.",
        .kind = "files",
        .folder = "church-texts",
        .listing = "",
        .pause_ms = 2000,
        .command_line_only = true,
    },
    .{
        .name = "state-codes",
        .title = "State codes (official codes of some states, the text files only)",
        .publisher = "Public.Resource.Org, on the Internet Archive (linked from law.resource.org)",
        .licence = "Edicts of government (Georgia v. Public.Resource.Org, 2020). These are copies of particular years, not the law in force today.",
        .kind = "files",
        .folder = "state-codes",
        .listing = "",
        .pause_ms = 1000,
        .command_line_only = true,
    },
    .{
        .name = "usuarium",
        .title = "Usuarium: catalogue of Latin liturgical books (descriptions and links, not scans)",
        .publisher = "Research Group of Liturgical History, Eötvös Loránd University (usuarium.elte.hu)",
        .licence = "CC BY-NC 4.0: credit Usuarium, no commercial use. Each file carries the credit.",
        .kind = "files",
        .folder = "usuarium",
        .listing = "https://usuarium.elte.hu/api/v1/sources?limit=500",
        // Their limit: one request every five seconds.
        .pause_ms = 5000,
    },
    .{
        .name = "pubmed",
        .title = "PubMed: citations and abstracts of biomedical literature (the yearly baseline and its daily updates, about 80 GB)",
        .publisher = "National Library of Medicine",
        .licence = "No fee; some abstracts may be under copyright. Credit NLM, do not use the PubMed name or logo as your own, and say if a copy you pass on is out of date (see the README in the folder at ftp.ncbi.nlm.nih.gov/pubmed/baseline).",
        .kind = "journals",
        .folder = "pubmed",
        .listing = "https://ftp.ncbi.nlm.nih.gov/pubmed/",
        .pause_ms = 400,
    },
    .{
        .name = "plos",
        .title = "PLOS: the full text of every article of the PLOS journals (one zip of JATS XML, about 10 GB)",
        .publisher = "Public Library of Science",
        .licence = "Open access, mostly CC BY; each article states its own licence.",
        .kind = "journals",
        .folder = "plos",
        .listing = "https://allof.plos.org/allofplos.zip",
    },
    .{
        .name = "europepmc",
        .title = "Europe PMC open-access subset: full text of open biomedical articles (JATS XML, about 175 GB)",
        .publisher = "Europe PMC, at EMBL-EBI",
        .licence = "Each article is under its own licence, mostly Creative Commons; read it before passing an article on (https://europepmc.org/downloads/openaccess).",
        .kind = "journals",
        .folder = "europepmc",
        // Their FTP server: the web address of the same folder asks every visitor to prove they are a person.
        .listing = "ftp://ftp.ebi.ac.uk/pub/databases/pmc/oa/",
        // It needs the `curl` and `gzip` programs.
        .command_line_only = true,
    },
};

pub fn find(name: []const u8) ?Collection {
    for (collections) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

pub const Item = struct {
    url: []const u8,
    /// Where it goes, under the collection's folder.
    path: []const u8,
    /// The file itself, when it was made from the listing and there is nothing more to ask for.
    content: ?[]const u8 = null,
    /// Where the publisher states the file's MD5 (`MD5(name)= hex`); checked before the file takes its name.
    md5_url: ?[]const u8 = null,
    /// For an FTP listing: the size and date it gives, which say when a file has been published again.
    size: u64 = 0,
    stamp: []const u8 = "",
    by_curl: bool = false,
};

/// The addresses of the links of an HTML page, as written (`href="..."` or `href='...'`).
pub fn links(arena: Allocator, html: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(html, at, "href=")) |i| {
        at = i + "href=".len;
        if (at >= html.len or (html[at] != '"' and html[at] != '\'')) continue;
        const end = std.mem.indexOfScalarPos(u8, html, at + 1, html[at]) orelse break;
        try out.append(arena, html[at + 1 .. end]);
        at = end + 1;
    }
    return out.items;
}

/// `link` as written on the page at `base`, made absolute.
fn absolute(arena: Allocator, base: []const u8, link: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, link, "://") != null) return link;
    const scheme = (std.mem.indexOf(u8, base, "://") orelse return link) + 3;
    const host = std.mem.indexOfScalarPos(u8, base, scheme, '/') orelse base.len;
    if (std.mem.startsWith(u8, link, "/")) return std.fmt.allocPrint(arena, "{s}{s}", .{ base[0..host], link });
    const last = std.mem.lastIndexOfScalar(u8, base, '/') orelse base.len;
    if (last < host) return std.fmt.allocPrint(arena, "{s}/{s}", .{ base, link });
    return std.fmt.allocPrint(arena, "{s}{s}", .{ base[0 .. last + 1], link });
}

/// A name from a link that is safe as a file name: percent-decoded, one path part, no hidden or parent names.
fn fileName(arena: Allocator, url: []const u8) Allocator.Error!?[]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, url, '/') orelse return null;
    const name = std.Uri.percentDecodeInPlace(try arena.dupe(u8, url[slash + 1 ..]));
    if (name.len == 0 or name.len > 200 or name[0] == '.') return null;
    for (name) |c| if (c < 0x20 or c == '/' or c == '\\') return null;
    return name;
}

/// The one zip of the whole U.S. Code that the download page offers.
pub fn uscodeItems(arena: Allocator, base: []const u8, html: []const u8) Allocator.Error![]const Item {
    for (try links(arena, html)) |link| {
        if (std.mem.indexOf(u8, link, "xml_uscAll@") == null or !std.mem.endsWith(u8, link, ".zip")) continue;
        const url = try absolute(arena, base, link);
        const name = (try fileName(arena, url)) orelse continue;
        const out = try arena.alloc(Item, 1);
        out[0] = .{ .url = url, .path = name };
        return out;
    }
    return &.{};
}

/// One entry of a GovInfo bulk data listing (`<file>` in its XML form).
const Listed = struct { name: []const u8, link: []const u8, folder: bool };

fn element(block: []const u8, comptime name: []const u8) ?[]const u8 {
    const open = "<" ++ name ++ ">";
    const at = (std.mem.indexOf(u8, block, open) orelse return null) + open.len;
    const end = std.mem.indexOfPos(u8, block, at, "</" ++ name ++ ">") orelse return null;
    return block[at..end];
}

pub fn govinfoListing(arena: Allocator, xml: []const u8) Allocator.Error![]const Listed {
    var out: std.ArrayList(Listed) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, xml, at, "<file>")) |start| {
        const end = std.mem.indexOfPos(u8, xml, start, "</file>") orelse break;
        const block = xml[start..end];
        at = end;
        try out.append(arena, .{
            .name = element(block, "name") orelse continue,
            .link = element(block, "link") orelse continue,
            .folder = std.mem.eql(u8, element(block, "folder") orelse "", "true"),
        });
    }
    return out.items;
}

/// Whether a file of a listing is one the `statutes` source reads: the XML of a title or a volume, or the zip of a
/// Congress's laws. Graphics, and the single laws the zip already holds, are left.
fn govinfoWanted(collection: []const u8, name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return false;
    if (name.len == 0 or name[0] == '.' or std.mem.indexOf(u8, name, "graphics") != null) return false;
    if (std.mem.eql(u8, collection, "public-laws")) return std.mem.startsWith(u8, name, "PLAW-") and std.mem.endsWith(u8, name, ".zip");
    const start: []const u8 = if (std.mem.eql(u8, collection, "ecfr")) "ECFR-" else "STATUTE-";
    return std.mem.startsWith(u8, name, start) and std.mem.endsWith(u8, name, ".xml");
}

/// The chapter files directly in the Michigan directory (not its yearly archive).
pub fn michiganItems(arena: Allocator, base: []const u8, html: []const u8) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    for (try links(arena, html)) |link| {
        if (!std.ascii.endsWithIgnoreCase(link, ".xml")) continue;
        const url = try absolute(arena, base, link);
        if (!std.mem.startsWith(u8, url, base) or std.mem.indexOfScalar(u8, url[base.len..], '/') != null) continue;
        const name = (try fileName(arena, url)) orelse continue;
        try out.append(arena, .{ .url = url, .path = name });
    }
    return out.items;
}

/// The article files of an FTP listing (`ls -l` lines): `PMCfirst_PMClast.xml.gz`.
pub fn europepmcItems(arena: Allocator, base: []const u8, listing: []const u8) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        // Permissions, links, owner, group, size, month, day, time or year, name.
        var fields = std.mem.tokenizeAny(u8, line, " \r\t");
        var f: [9][]const u8 = undefined;
        var n: usize = 0;
        while (fields.next()) |one| : (n += 1) {
            if (n == f.len) break;
            f[n] = one;
        }
        const name = if (n == f.len) f[8] else continue;
        if (!std.mem.startsWith(u8, name, "PMC") or !std.mem.endsWith(u8, name, ".xml.gz")) continue;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.') break;
        } else try out.append(arena, .{
            .url = try std.fmt.allocPrint(arena, "{s}{s}", .{ base, name }),
            .path = try arena.dupe(u8, name),
            .size = std.fmt.parseInt(u64, f[4], 10) catch continue,
            .stamp = try std.fmt.allocPrint(arena, "{s} {s} {s} {s}", .{ f[4], f[5], f[6], f[7] }),
        });
    }
    return out.items;
}

/// One file by the `curl` program: over FTP, which Zig has no client for, or from a server its TLS cannot talk to
/// (ftp.ncbi.nlm.nih.gov). An FTP file is checked by the listed size and `gzip`; an HTTPS one by the publisher's MD5.
fn curlFetch(io: Io, arena: Allocator, item: Item, dir: []const u8, options: Options) Error!Outcome {
    const ftp = std.mem.startsWith(u8, item.url, "ftp://");
    if (!ftp and !(std.mem.startsWith(u8, item.url, "https://") and item.md5_url != null)) return error.BadAddress;
    const cwd = Io.Dir.cwd();
    const final = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, item.path });
    const part = try std.fmt.allocPrint(arena, "{s}.part", .{final});
    const tag_path = try std.fmt.allocPrint(arena, "{s}.tag", .{part});
    if (cwd.statFile(io, final, .{})) |st| {
        // A file with a checksum took its name only after matching it, and is not published again under that name.
        if (!ftp or st.size == item.size) return .already_here;
    } else |_| {}
    if (std.fs.path.dirname(final)) |parent| cwd.createDirPath(io, parent) catch return error.Io;
    if (kiwix.freeBytes(dir)) |free| if (free < item.size + kiwix.free_margin) return error.DiskFull;
    var resumed = false;
    if (cwd.statFile(io, part, .{})) |st| {
        // Over FTP a partial file is carried on only if it is the beginning of the file as it is listed now.
        const same = !ftp or (st.size <= item.size and std.mem.eql(u8, cwd.readFileAlloc(io, tag_path, arena, .limited(256)) catch "", item.stamp));
        resumed = st.size > 0 and same;
        if (!resumed) cwd.deleteFile(io, part) catch return error.Io;
    } else |_| {}
    if (ftp) cwd.writeFile(io, .{ .sub_path = tag_path, .data = item.stamp }) catch return error.Io;
    const whole = ftp and if (cwd.statFile(io, part, .{})) |st| st.size == item.size else |_| false;
    var failed: ?Error = null;
    if (!whole) run(io, arena, &.{ "curl", "--silent", "--fail", "--proto", if (ftp) "=ftp" else "=https", "--user", "anonymous:dksearch@", "--user-agent", options.user_agent, "--continue-at", "-", "--speed-limit", "1", "--speed-time", "120", "--output", part, "--url", item.url }) catch |e| {
        failed = e;
    };
    if (ftp) {
        if (failed) |e| return e;
        const got = cwd.statFile(io, part, .{}) catch return error.Io;
        if (got.size != item.size) return error.Incomplete;
        run(io, arena, &.{ "gzip", "--test", "--", part }) catch |e| {
            if (e != error.Network) return e;
            cwd.deleteFile(io, part) catch {};
            return error.NotTheFile;
        };
    } else {
        // A server refuses to carry on a file that is already whole, so the checksum decides.
        const file = cwd.openFile(io, part, .{}) catch return failed orelse error.Io;
        defer file.close(io);
        const size = file.length(io) catch return error.Io;
        if (!try md5Matches(io, file, size, try curlText(io, arena, item.md5_url.?, options))) {
            if (failed) |e| return e;
            cwd.deleteFile(io, part) catch {};
            return error.NotTheFile;
        }
    }
    cwd.rename(part, cwd, final, io) catch return error.Io;
    cwd.deleteFile(io, tag_path) catch {};
    return if (resumed) .resumed else .fetched;
}

/// Runs a program without a shell; `error.Network` when it ends badly.
fn run(io: Io, arena: Allocator, argv: []const []const u8) Error!void {
    const r = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.NotAvailable,
        else => error.Network,
    };
    if (r.term != .exited or r.term.exited != 0) return error.Network;
}

/// The record files of one PubMed folder, each with where its checksum is.
pub fn pubmedItems(arena: Allocator, base: []const u8, html: []const u8) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    for (try links(arena, html)) |link| {
        if (!std.mem.startsWith(u8, link, "pubmed") or !std.mem.endsWith(u8, link, ".xml.gz")) continue;
        for (link) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.') break;
        } else {
            const url = try absolute(arena, base, link);
            try out.append(arena, .{ .url = url, .path = try arena.dupe(u8, link), .md5_url = try std.fmt.allocPrint(arena, "{s}.md5", .{url}), .by_curl = true });
        }
    }
    return out.items;
}

/// The volume zips and metadata of one reporter, from its listing.
pub fn reporterItems(arena: Allocator, base: []const u8, slug: []const u8, html: []const u8) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    for (try links(arena, html)) |link| {
        const url = try absolute(arena, base, link);
        if (!std.mem.startsWith(u8, url, base) or std.mem.indexOfScalar(u8, url[base.len..], '/') != null) continue;
        const name = (try fileName(arena, url)) orelse continue;
        // The page scans (.pdf, .tar) are many times larger and are not read.
        if (!std.mem.endsWith(u8, name, ".zip") and !std.mem.endsWith(u8, name, "Metadata.json")) continue;
        try out.append(arena, .{ .url = url, .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ slug, name }) });
    }
    return out.items;
}

pub fn validReporter(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 40) return false;
    for (slug) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

pub const Options = struct {
    user_agent: []const u8 = "dksearch-legal-download/0.1",
    /// Only for tests against a local server.
    allow_http: bool = false,
    /// A server silent for this long is given up on; what arrived is kept for resuming.
    stall_seconds: u32 = 120,
};

fn schemeOk(url: []const u8, options: Options) bool {
    return std.mem.startsWith(u8, url, "https://") or (options.allow_http and std.mem.startsWith(u8, url, "http://"));
}

/// A page fetched by the `curl` program, for a server Zig's TLS cannot talk to: usuarium.elte.hu speaks only TLS 1.2
/// and asks every visitor for a certificate (docs/decisions/0132). No shell, HTTPS only, no redirects.
fn curlText(io: Io, arena: Allocator, url: []const u8, options: Options) Error![]const u8 {
    const ftp = std.mem.startsWith(u8, url, "ftp://");
    if (!ftp and !std.mem.startsWith(u8, url, "https://")) return error.BadAddress;
    const r = std.process.run(arena, io, .{
        .argv = &.{ "curl", "--silent", "--fail", "--proto", if (ftp) "=ftp" else "=https", "--max-time", "120", "--user-agent", options.user_agent, "--url", url },
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(150), .clock = .awake } },
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.NotAvailable,
        else => error.Network,
    };
    return switch (r.term) {
        .exited => |code| switch (code) {
            0 => r.stdout,
            // 22 is `--fail`: the server answered with an error.
            22 => error.Refused,
            else => error.Network,
        },
        else => error.Network,
    };
}

/// The files of `collection` (for case law, those of `reporters`). `listing` replaces the collection's own address in
/// tests.
pub fn list(gpa: Allocator, io: Io, arena: Allocator, collection: Collection, listing: []const u8, reporters: []const []const u8, options: Options) Error![]const Item {
    const page = struct {
        fn get(g: Allocator, i: Io, a: Allocator, url: []const u8, o: Options) Error![]const u8 {
            return kiwix.fetchText(g, i, a, url, 8 * 1024 * 1024, .{ .user_agent = o.user_agent, .allow_http = o.allow_http }) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.Refused => error.Refused,
                else => error.Network,
            };
        }
    }.get;
    if (std.mem.eql(u8, collection.name, "europepmc")) return europepmcItems(arena, listing, try curlText(io, arena, listing, options));
    if (std.mem.eql(u8, collection.name, "plos")) {
        const one = try arena.alloc(Item, 1);
        one[0] = .{ .url = listing, .path = "allofplos.zip" };
        return one;
    }
    if (std.mem.eql(u8, collection.name, "pubmed")) {
        var found: std.ArrayList(Item) = .empty;
        // The baseline first: the updates replace and delete records of it.
        for ([_][]const u8{ "baseline/", "updatefiles/" }) |sub| {
            const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ listing, sub });
            try found.appendSlice(arena, try pubmedItems(arena, url, try curlText(io, arena, url, options)));
            io.sleep(.fromMilliseconds(collection.pause_ms), .awake) catch return error.Cancelled;
        }
        return found.items;
    }
    if (std.mem.eql(u8, collection.name, "michigan-court-rules")) {
        const one = try arena.alloc(Item, 1);
        one[0] = .{ .url = listing, .path = "michigan-court-rules.pdf" };
        return one;
    }
    if (std.mem.eql(u8, collection.name, "usuarium")) {
        var found: std.ArrayList(Item) = .empty;
        // A next page is followed only if it is another page of the same list.
        const same = listing[0..(std.mem.indexOfScalar(u8, listing, '?') orelse listing.len)];
        var url = listing;
        for (0..200) |_| {
            const got = usuarium.parse(arena, try curlText(io, arena, url, options)) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.BadPage => error.NotTheFile,
            };
            for (got.books) |b| try found.append(arena, .{ .url = b.url, .path = b.path, .content = b.text });
            url = got.next orelse return found.items;
            if (!std.mem.startsWith(u8, url, same)) return error.BadAddress;
            io.sleep(.fromMilliseconds(collection.pause_ms), .awake) catch return error.Cancelled;
        }
        return error.BadAddress;
    }
    // GovInfo's bulk data is a tree of folders, each with its own listing, two deep at most.
    if (std.mem.startsWith(u8, collection.listing, "https://www.govinfo.gov/")) {
        var found: std.ArrayList(Item) = .empty;
        const Folder = struct { url: []const u8, path: []const u8, depth: u8 };
        var waiting: std.ArrayList(Folder) = .empty;
        try waiting.append(arena, .{ .url = listing, .path = "", .depth = 0 });
        var next: usize = 0;
        while (next < waiting.items.len) : (next += 1) {
            if (next >= 1000) return error.BadAddress;
            const folder = waiting.items[next];
            for (try govinfoListing(arena, try page(gpa, io, arena, folder.url, options))) |entry| {
                if (entry.folder) {
                    const name = (try fileName(arena, entry.link)) orelse continue;
                    if (folder.depth < 2 and !std.mem.eql(u8, name, "resources") and std.mem.startsWith(u8, entry.link, listing))
                        try waiting.append(arena, .{ .url = entry.link, .path = try std.fmt.allocPrint(arena, "{s}{s}/", .{ folder.path, name }), .depth = folder.depth + 1 });
                } else if (govinfoWanted(collection.name, entry.name) and schemeOk(entry.link, options)) {
                    try found.append(arena, .{ .url = entry.link, .path = try std.fmt.allocPrint(arena, "{s}{s}", .{ folder.path, entry.name }) });
                }
            }
            io.sleep(.fromMilliseconds(collection.pause_ms), .awake) catch return error.Cancelled;
        }
        return found.items;
    }
    if (std.mem.eql(u8, collection.name, "uscode")) return uscodeItems(arena, listing, try page(gpa, io, arena, listing, options));
    if (std.mem.eql(u8, collection.name, "michigan-laws")) return michiganItems(arena, listing, try page(gpa, io, arena, listing, options));
    var out: std.ArrayList(Item) = .empty;
    for (reporters) |slug| {
        if (!validReporter(slug)) return error.BadAddress;
        const url = try std.fmt.allocPrint(arena, "{s}{s}/", .{ listing, slug });
        const found = try reporterItems(arena, url, slug, try page(gpa, io, arena, url, options));
        try out.appendSlice(arena, found);
        io.sleep(.fromMilliseconds(collection.pause_ms), .awake) catch return error.Cancelled;
    }
    return out.items;
}

/// The most redirects a download follows (the Internet Archive sends each one on to a data server).
const redirects: http.Client.Request.RedirectBehavior = @fromBackingInt(3);

pub const Outcome = enum { fetched, resumed, already_here };

const Task = union(enum) {
    done: Error!Outcome,
    watch: kiwix.Error,
};

/// Fetches one item into `dir`. See the module comment for what "already here" means.
pub fn fetch(gpa: Allocator, io: Io, arena: Allocator, item: Item, dir: []const u8, control: *connector.Control, options: Options) Error!Outcome {
    if (item.content) |content| return write(io, arena, item.path, content, dir);
    if (item.by_curl or std.mem.startsWith(u8, item.url, "ftp://")) return curlFetch(io, arena, item, dir, options);
    var activity: kiwix.Activity = .{};
    activity.last_ns.store(kiwix.nowNs(io), .monotonic);
    var buffer: [2]Task = undefined;
    var select: Io.Select(Task) = .init(io, &buffer);
    select.concurrent(.done, transfer1, .{ gpa, io, arena, item, dir, control, options, &activity }) catch return error.Network;
    select.concurrent(.watch, kiwix.watchTask, .{ io, control, &activity, options.stall_seconds }) catch {
        select.cancelDiscard();
        return error.Network;
    };
    const first = select.await() catch {
        select.cancelDiscard();
        return error.Cancelled;
    };
    select.cancelDiscard();
    return switch (first) {
        .done => |r| r,
        .watch => |e| if (e == error.Cancelled) error.Cancelled else error.Network,
    };
}

fn write(io: Io, arena: Allocator, path: []const u8, content: []const u8, dir: []const u8) Error!Outcome {
    const cwd = Io.Dir.cwd();
    const final = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, path });
    if (cwd.readFileAlloc(io, final, arena, .limited(content.len + 1))) |old| {
        if (std.mem.eql(u8, old, content)) return .already_here;
    } else |_| {}
    if (std.fs.path.dirname(final)) |parent| cwd.createDirPath(io, parent) catch return error.Io;
    const part = try std.fmt.allocPrint(arena, "{s}.part", .{final});
    cwd.writeFile(io, .{ .sub_path = part, .data = content }) catch return error.Io;
    cwd.rename(part, cwd, final, io) catch return error.Io;
    return .fetched;
}

/// What the server calls this version of a file, for `If-Range`; empty when it says nothing usable.
fn versionOf(head: http.Client.Response.Head) []const u8 {
    var modified: []const u8 = "";
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (h.value.len > 200) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "etag") and !std.mem.startsWith(u8, h.value, "W/")) return h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "last-modified")) modified = h.value;
    }
    return modified;
}

fn transfer1(gpa: Allocator, io: Io, arena: Allocator, item: Item, dir: []const u8, control: *connector.Control, options: Options, activity: *kiwix.Activity) Error!Outcome {
    if (!have_http) return error.NotAvailable;
    if (!schemeOk(item.url, options)) return error.BadAddress;
    const cwd = Io.Dir.cwd();
    const final = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, item.path });
    const part = try std.fmt.allocPrint(arena, "{s}.part", .{final});
    if (std.fs.path.dirname(final)) |parent| cwd.createDirPath(io, parent) catch return error.Io;

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    cabundle.load(&client.ca_bundle, gpa, io, .builtin) catch return error.Network;
    client.now = Io.Clock.real.now(io);
    const uri = std.Uri.parse(item.url) catch return error.BadAddress;

    if (cwd.statFile(io, final, .{})) |st| {
        // Complete already, if the size is the server's.
        var request = client.request(.HEAD, uri, .{ .redirect_behavior = redirects, .keep_alive = false, .headers = .{ .user_agent = .{ .override = options.user_agent }, .accept_encoding = .{ .override = "identity" } } }) catch return error.Network;
        defer request.deinit();
        request.sendBodiless() catch return error.Network;
        var moved: [8 * 1024]u8 = undefined;
        const response = request.receiveHead(&moved) catch return error.Network;
        if (response.head.status != .ok) return error.Refused;
        if (response.head.content_length) |n| if (n == st.size) return .already_here;
    } else |_| {}

    var file = cwd.createFile(io, part, .{ .truncate = false, .read = true }) catch return error.Io;
    defer file.close(io);
    var have = file.length(io) catch return error.Io;
    // A file may be published again under the same name, and its new end must not be joined to the old beginning:
    // only a zip is resumed, and only if the server still has the version the partial file was taken from.
    const tag_path = try std.fmt.allocPrint(arena, "{s}.tag", .{part});
    var version: []const u8 = "";
    if (have > 0) {
        if (std.mem.endsWith(u8, item.path, ".zip") or item.md5_url != null) version = cwd.readFileAlloc(io, tag_path, arena, .limited(256)) catch "";
        if (version.len == 0) {
            file.setLength(io, 0) catch return error.Io;
            have = 0;
        }
    }
    var range_buf: [48]u8 = undefined;
    var extra_buf: [2]http.Header = undefined;
    const extra: []const http.Header = if (have > 0) blk: {
        extra_buf[0] = .{ .name = "range", .value = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{have}) catch unreachable };
        extra_buf[1] = .{ .name = "if-range", .value = version };
        break :blk &extra_buf;
    } else &.{};
    var request = client.request(.GET, uri, .{
        .redirect_behavior = redirects,
        .keep_alive = false,
        .headers = .{ .user_agent = .{ .override = options.user_agent }, .accept_encoding = .{ .override = "identity" } },
        .extra_headers = extra,
    }) catch return error.Network;
    defer request.deinit();
    request.sendBodiless() catch return error.Network;
    var moved: [8 * 1024]u8 = undefined;
    var response = request.receiveHead(&moved) catch return error.Network;
    // A download sent on elsewhere must still be encrypted.
    if (!options.allow_http and !std.mem.eql(u8, request.uri.scheme, "https")) return error.BadAddress;
    const status: u16 = @backingInt(response.head.status);
    if (status == 416) {
        // The partial file does not fit the file as it is now: the next run starts over.
        cwd.deleteFile(io, part) catch {};
        return error.Incomplete;
    }
    if (status != 200 and status != 206) return error.Refused;
    const resumed = status == 206 and have > 0;
    if (status == 200 and have > 0) {
        file.setLength(io, 0) catch return error.Io;
        have = 0;
    }
    if (status == 200) {
        const tag = versionOf(response.head);
        cwd.writeFile(io, .{ .sub_path = tag_path, .data = tag }) catch {};
    }
    const total: ?u64 = if (response.head.content_length) |n| have + n else null;
    if (total) |t| if (kiwix.freeBytes(dir)) |free| if (free < (t - have) + kiwix.free_margin) return error.DiskFull;

    var transfer: [64]u8 = undefined;
    const body = response.reader(&transfer);
    var chunk: [64 * 1024]u8 = undefined;
    var done = have;
    control.setProgress(done, total orelse 0);
    while (true) {
        if (control.isCancelled()) return error.Cancelled;
        const n = body.readSliceShort(&chunk) catch return error.Network;
        if (n == 0) break;
        file.writePositionalAll(io, chunk[0..n], done) catch return error.Io;
        done += n;
        control.setProgress(done, total orelse 0);
        activity.last_ns.store(kiwix.nowNs(io), .monotonic);
    }
    if (total) |t| if (done != t) return error.Incomplete;
    var matches = true;
    if (item.md5_url) |at| {
        const stated = kiwix.fetchText(gpa, io, arena, at, 4096, .{ .user_agent = options.user_agent, .allow_http = options.allow_http }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Network,
        };
        matches = try md5Matches(io, file, done, stated);
    }
    if (!matches or !looksRight(io, file, done, item.path)) {
        cwd.deleteFile(io, part) catch {};
        cwd.deleteFile(io, tag_path) catch {};
        return error.NotTheFile;
    }
    cwd.rename(part, cwd, final, io) catch return error.Io;
    cwd.deleteFile(io, tag_path) catch {};
    return if (resumed) .resumed else .fetched;
}

/// Whether `stated` (a line ending in 32 hexadecimal digits) is the MD5 of the first `size` bytes of `file`.
fn md5Matches(io: Io, file: Io.File, size: u64, stated: []const u8) Error!bool {
    const line = std.mem.trim(u8, stated, " \r\n\t");
    if (line.len < 32) return false;
    var want: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&want, line[line.len - 32 ..]) catch return false;
    var hash = std.crypto.hash.Md5.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    var at: u64 = 0;
    while (at < size) {
        var bufs = [_][]u8{chunk[0..@intCast(@min(chunk.len, size - at))]};
        const n = file.readPositional(io, &bufs, at) catch return error.Io;
        if (n == 0) return false;
        hash.update(chunk[0..n]);
        at += n;
    }
    var got: [16]u8 = undefined;
    hash.final(&got);
    return std.mem.eql(u8, &got, &want);
}

/// A zip must have its closing record, and nothing may be a web page sent in place of a file.
fn looksRight(io: Io, file: Io.File, size: u64, path: []const u8) bool {
    if (size == 0) return false;
    var head: [64]u8 = undefined;
    var bufs = [_][]u8{&head};
    const n = file.readPositional(io, &bufs, 0) catch return false;
    const start = std.mem.trimStart(u8, head[0..n], " \r\n\t");
    // Some state codes are published as web pages; anything else that opens like one is an error page.
    const is_page = std.ascii.endsWithIgnoreCase(path, ".html") or std.ascii.endsWithIgnoreCase(path, ".htm");
    if (!is_page and (std.ascii.startsWithIgnoreCase(start, "<!doctype html") or std.ascii.startsWithIgnoreCase(start, "<html"))) return false;
    if (std.mem.endsWith(u8, path, ".pdf")) return std.mem.startsWith(u8, head[0..n], "%PDF-");
    if (!std.mem.endsWith(u8, path, ".zip")) return true;
    var tail: [66 * 1024]u8 = undefined;
    const want: usize = @intCast(@min(size, tail.len));
    var got: usize = 0;
    while (got < want) {
        var part = [_][]u8{tail[got..want]};
        const r = file.readPositional(io, &part, size - want + got) catch return false;
        if (r == 0) return false;
        got += r;
    }
    return std.mem.indexOf(u8, tail[0..want], "PK\x05\x06") != null;
}

const testing = std.testing;
const nettest = @import("connectors/nettest.zig");

test "the listings give the files that are read, and no others" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const us = try uscodeItems(a, "https://uscode.house.gov/download.html",
        \\<a href="download/releasepoints/us/pl/119/1/xml_usc18@119-1.zip">18</a>
        \\<a href="download/releasepoints/us/pl/119/1/xml_uscAll@119-1.zip">All</a>
    );
    try testing.expectEqual(@as(usize, 1), us.len);
    try testing.expectEqualStrings("https://uscode.house.gov/download/releasepoints/us/pl/119/1/xml_uscAll@119-1.zip", us[0].url);
    try testing.expectEqualStrings("xml_uscAll@119-1.zip", us[0].path);
    const mi = try michiganItems(a, "https://l.example/documents/mcl/",
        \\<A HREF="/documents/">[To Parent Directory]</A><A HREF="/documents/mcl/archive/">archive</A>
        \\<A HREF="/documents/mcl/CAUTION.tif">x</A><A HREF="/documents/mcl/Chapter%201.xml">Chapter 1.xml</A>
        \\<A HREF="/documents/mcl/archive/2020.xml">old</A><A HREF="/documents/mcl/%2e%2e%2fetc.xml">bad</A>
    );
    try testing.expectEqual(@as(usize, 1), mi.len);
    try testing.expectEqualStrings("Chapter 1.xml", mi[0].path);
    const cap = try reporterItems(a, "https://c.example/mich/", "mich",
        \\<a href='https://c.example/'>Home</a><a href='https://c.example/mich/1.zip'>1</a><a href='https://c.example/mich/1.pdf'>p</a>
        \\<a href='https://c.example/mich/CasesMetadata.json'>m</a><a href='https://elsewhere.example/mich/2.zip'>no</a>
    );
    try testing.expectEqual(@as(usize, 2), cap.len);
    try testing.expectEqualStrings("mich/1.zip", cap[0].path);
    try testing.expect(validReporter("mich-app") and !validReporter("../x") and !validReporter(""));
    // Two are searched work by work (`librarydl`) and have no listing.
    for (collections) |c| try testing.expect(c.licence.len > 0 and (c.listing.len == 0 or std.mem.startsWith(u8, c.listing, "https://") or std.mem.startsWith(u8, c.listing, "ftp://")));
}

test "a file is fetched, left alone when whole, resumed when partly there, and a web page is refused" {
    if (!have_http) return error.SkipZigTest;
    var srv: nettest.TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/a.xml", .content_type = "text/xml", .body = "<law>0123456789</law>", .ranges = true },
        .{ .path = "/r.zip", .content_type = "application/zip", .body = "0123456789PK\x05\x06", .ranges = true },
        .{ .path = "/page.xml", .body = "<!DOCTYPE html><p>Not found</p>" },
    });
    defer srv.stop();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var ub: [64]u8 = undefined;
    const item: Item = .{ .url = try a.dupe(u8, srv.url(&ub, "/a.xml")), .path = "sub/a.xml" };
    var control: connector.Control = .{};
    const options: Options = .{ .allow_http = true };
    try testing.expectEqual(Outcome.fetched, try fetch(testing.allocator, testing.io, a, item, dir, &control, options));
    try testing.expectEqual(Outcome.already_here, try fetch(testing.allocator, testing.io, a, item, dir, &control, options));
    // A run that was stopped part of the way.
    try tmp.dir.deleteFile(testing.io, "sub/a.xml");
    // An XML file may have been published again since, so it is fetched from the start.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/a.xml.part", .data = "<old>01" });
    try testing.expectEqual(Outcome.fetched, try fetch(testing.allocator, testing.io, a, item, dir, &control, options));
    try testing.expectEqualStrings("<law>0123456789</law>", try tmp.dir.readFileAlloc(testing.io, "sub/a.xml", a, .limited(100)));
    var ub3: [64]u8 = undefined;
    const zip: Item = .{ .url = try a.dupe(u8, srv.url(&ub3, "/r.zip")), .path = "r.zip" };
    // Without knowing which version the beginning came from, a zip is not resumed either.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "r.zip.part", .data = "XXXXX" });
    try testing.expectEqual(Outcome.fetched, try fetch(testing.allocator, testing.io, a, zip, dir, &control, options));
    try tmp.dir.deleteFile(testing.io, "r.zip");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "r.zip.part", .data = "01234" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "r.zip.part.tag", .data = "\"v1\"" });
    try testing.expectEqual(Outcome.resumed, try fetch(testing.allocator, testing.io, a, zip, dir, &control, options));
    try testing.expectEqualStrings("0123456789PK\x05\x06", try tmp.dir.readFileAlloc(testing.io, "r.zip", a, .limited(100)));
    var ub2: [64]u8 = undefined;
    const page: Item = .{ .url = srv.url(&ub2, "/page.xml"), .path = "page.xml" };
    try testing.expectError(error.NotTheFile, fetch(testing.allocator, testing.io, a, page, dir, &control, options));
    try testing.expectError(error.BadAddress, fetch(testing.allocator, testing.io, a, item, dir, &control, .{}));
}

test "PubMed's listing gives its record files, and a file that does not match its checksum is refused" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = try pubmedItems(a, "https://f.example/pubmed/baseline/",
        \\<a href="../">up</a><a href="pubmed26n0001.xml.gz">a</a><a href="pubmed26n0001.xml.gz.md5">m</a><a href="pubmed/../x.xml.gz">bad</a>
    );
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("https://f.example/pubmed/baseline/pubmed26n0001.xml.gz.md5", got[0].md5_url.?);
    if (!have_http) return;
    var srv: nettest.TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/f.gz", .body = "abc" },
        .{ .path = "/good.md5", .body = "MD5(f.gz)= 900150983cd24fb0d6963f7d28e17f72\n" },
        .{ .path = "/bad.md5", .body = "MD5(f.gz)= 00000000000000000000000000000000\n" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var control: connector.Control = .{};
    const options: Options = .{ .allow_http = true };
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    var b3: [64]u8 = undefined;
    const url = try a.dupe(u8, srv.url(&b1, "/f.gz"));
    try testing.expectError(error.NotTheFile, fetch(testing.allocator, testing.io, a, .{ .url = url, .path = "f.gz", .md5_url = srv.url(&b2, "/bad.md5") }, dir, &control, options));
    try testing.expectEqual(Outcome.fetched, try fetch(testing.allocator, testing.io, a, .{ .url = url, .path = "f.gz", .md5_url = srv.url(&b3, "/good.md5") }, dir, &control, options));
}

test "an FTP listing gives the article files with their sizes, and nothing else" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const got = try europepmcItems(
        ar.allocator(),
        "ftp://f.example/oa/",
        "drwxrwxr-x 4 ftp ftp 62 Nov 27 2012 PMCdir\r\n" ++
            "-rw-rw-r-- 1 ftp ftp 238748872 Dec 26 13:59 PMC10000002_PMC10010000.xml.gz\r\n" ++
            "-rw-rw-r-- 1 ftp ftp 12 Dec 26 13:59 pmcid.txt.gz\r\n" ++
            "-rw-rw-r-- 1 ftp ftp 12 Dec 26 13:59 PMC../x.xml.gz\r\n",
    );
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(@as(u64, 238748872), got[0].size);
    try testing.expectEqualStrings("ftp://f.example/oa/PMC10000002_PMC10010000.xml.gz", got[0].url);
}

test "a GovInfo listing gives its folders and the files the statutes source reads" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const got = try govinfoListing(ar.allocator(),
        \\<data><files><file><folder>true</folder><link>https://www.govinfo.gov/bulkdata/xml/STATUTE/100</link><name>100</name></file>
        \\<file><folder>false</folder><link>https://www.govinfo.gov/bulkdata/STATUTE/100/STATUTE-100.xml</link><name>STATUTE-100.xml</name></file></files></data>
    );
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expect(got[0].folder and !got[1].folder);
    try std.testing.expect(govinfoWanted("statutes-at-large", got[1].name));
    try std.testing.expect(!govinfoWanted("statutes-at-large", "STATUTE-100-graphics.zip"));
    try std.testing.expect(govinfoWanted("public-laws", "PLAW-119-public.zip"));
    try std.testing.expect(!govinfoWanted("public-laws", "PLAW-119publ1.xml"));
    try std.testing.expect(!govinfoWanted("ecfr", "../ECFR-title1.xml"));
}
