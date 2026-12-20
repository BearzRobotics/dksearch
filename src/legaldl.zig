//! Fetching the public legal collections (docs/decisions/0093): first a list of what a collection holds and its size,
//! then the files, when the administrator says so. The publishers give no checksums for most files, so a file is
//! checked by its size and first bytes, and the record kept beside the files says so.
//!
//! Collections: `uscode`, `michigan`, `govinfo:NAME[:YEAR]` (ECFR, CFR, COMPS, PLAW, FR, STATUTE),
//! `cap:REPORTER`, `courtlistener`, `california` (the newest session's database) and `texas` (a ZIP of chapters for each code).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;
const build_options = @import("build_options");
const connector = @import("connector.zig");
const kiwix = @import("kiwix.zig");
const cap = @import("connectors/dump/cap.zig");

const have_http = build_options.crawler;
const fetch = if (have_http) @import("connectors/crawl/fetch.zig") else struct {};
const cabundle = if (have_http) @import("connectors/crawl/cabundle.zig") else struct {};

pub const Options = struct {
    user_agent: []const u8 = "dksearch-legal-downloader/0.1 (a personal search index; https://github.com/BearzRobotics/dksearch)",
    uscode_page: []const u8 = "https://uscode.house.gov/download.html",
    michigan_dir: []const u8 = "https://legislature.mi.gov/documents/mcl/",
    govinfo_json: []const u8 = "https://www.govinfo.gov/bulkdata/json/",
    govinfo_files: []const u8 = "https://www.govinfo.gov/bulkdata/",
    cap_root: []const u8 = "https://static.case.law/",
    courtlistener_root: []const u8 = "https://com-courtlistener-storage.s3.us-west-2.amazonaws.com/",
    california_dir: []const u8 = "https://downloads.leginfo.legislature.ca.gov/",
    texas_codes: []const u8 = "https://statutes.capitol.texas.gov/assets/StatuteCodeDownloads.json",
    texas_files: []const u8 = "https://tcss.legis.texas.gov/resources",
    /// Between requests. The Michigan Legislature asks for at most one a second.
    delay_ms: u32 = 250,
    michigan_delay_ms: u32 = 1050,
    /// Allow `http://` addresses. Only for tests against a local server.
    allow_http: bool = false,
    stall_seconds: u32 = 60,
    /// Space left free on the disk, beyond what is to be fetched.
    reserve_bytes: u64 = 5 * 1024 * 1024 * 1024,
};

pub const Item = struct {
    url: []const u8,
    /// Where it goes, below the download folder.
    path: []const u8,
    /// 0: the publisher does not say.
    size: u64 = 0,
    /// When the publisher last changed it (read as UTC), for files that keep their name; 0: not asked.
    modified: i64 = 0,
};

pub const Plan = struct {
    collection: []const u8,
    listed_at: i64 = 0,
    items: []const Item,
    /// Sum of the known sizes.
    bytes: u64 = 0,
    unknown: u64 = 0,
};

pub const Report = struct { fetched: u64 = 0, skipped: u64 = 0, failed: u64 = 0, bytes: u64 = 0 };

pub const Error = error{
    NotAvailable,
    UnknownCollection,
    /// A listing could not be read or understood.
    BadListing,
    Network,
    Cancelled,
    /// Not enough room on the disk.
    NoSpace,
    Io,
    OutOfMemory,
};

const govinfo_collections = [_][]const u8{ "ECFR", "CFR", "COMPS", "PLAW", "FR", "STATUTE" };
const max_items = 500_000;
/// `Item.modified` for a file that cannot be told from a newer one: later than any file on disk.
const always_again: i64 = 1 << 62;
const max_listing = 64 * 1024 * 1024;

pub fn validSpec(spec: []const u8) bool {
    if (std.mem.eql(u8, spec, "uscode") or std.mem.eql(u8, spec, "michigan") or std.mem.eql(u8, spec, "courtlistener") or std.mem.eql(u8, spec, "california") or std.mem.eql(u8, spec, "texas")) return true;
    var it = std.mem.splitScalar(u8, spec, ':');
    const kind = it.next().?;
    const name = it.next() orelse return false;
    const year = it.next();
    if (it.next() != null) return false;
    if (std.mem.eql(u8, kind, "cap")) {
        if (year != null or name.len == 0 or name.len > 40) return false;
        for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
        return true;
    }
    if (!std.mem.eql(u8, kind, "govinfo")) return false;
    if (year) |y| {
        if (y.len == 0 or y.len > 4) return false;
        for (y) |c| if (!std.ascii.isDigit(c)) return false;
    }
    for (govinfo_collections) |g| if (std.mem.eql(u8, g, name)) return true;
    return false;
}

/// A file or folder name from a publisher: nothing that could leave the download folder.
fn safeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 200 or name[0] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, " ._-@()", c) == null) return false;
    return true;
}

fn safePath(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (!safeName(part)) return false;
    return true;
}

fn schemeOk(url: []const u8, o: Options) bool {
    return std.mem.startsWith(u8, url, "https://") or (o.allow_http and std.mem.startsWith(u8, url, "http://"));
}

fn percentDecode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, s);
    return std.Uri.percentDecodeInPlace(out);
}

// ------------------------------------------------------------------ listing

const Lister = struct {
    gpa: Allocator,
    arena: Allocator,
    client: *http.Client,
    control: *connector.Control,
    o: Options,
    items: std.ArrayList(Item) = .empty,
    requests: u64 = 0,

    fn wait(self: *Lister, ms: u32) Error!void {
        var left = ms;
        while (left > 0) {
            if (self.control.isCancelled()) return error.Cancelled;
            const step = @min(left, 200);
            self.client.io.sleep(.fromMilliseconds(step), .awake) catch return error.Cancelled;
            left -= step;
        }
        if (self.control.isCancelled()) return error.Cancelled;
    }

    /// A listing page, following redirects, a few tries for a busy server.
    fn page(self: *Lister, url_in: []const u8, delay: u32) Error![]const u8 {
        if (!have_http) return error.NotAvailable;
        var url = url_in;
        var tries: u32 = 0;
        var hops: u32 = 0;
        while (true) {
            if (!schemeOk(url, self.o)) return error.BadListing;
            try self.wait(if (self.requests == 0) 0 else delay);
            self.requests += 1;
            const r = fetch.get(self.client, self.arena, .{ .url = url, .user_agent = self.o.user_agent, .accept = "application/json, text/html, application/xml, */*", .max_body_bytes = max_listing }, .fromSeconds(120)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Cancelled,
                else => {
                    tries += 1;
                    if (tries >= 4) return error.Network;
                    try self.wait(2000 * tries);
                    continue;
                },
            };
            if (r.status >= 200 and r.status < 300) return r.body;
            if (r.status >= 300 and r.status < 400) {
                hops += 1;
                if (hops > 5) return error.BadListing;
                url = try kiwix.resolveLocation(self.arena, url, r.location orelse return error.BadListing);
                continue;
            }
            tries += 1;
            if (tries >= 4 or (r.status != 429 and r.status < 500)) return error.BadListing;
            try self.wait(2000 * tries);
        }
    }

    fn add(self: *Lister, url: []const u8, path: []const u8, size: u64) Error!void {
        if (!safePath(path) or !schemeOk(url, self.o)) return;
        if (self.items.items.len >= max_items) return error.BadListing;
        try self.items.append(self.arena, .{ .url = url, .path = path, .size = size });
    }

    fn uscode(self: *Lister) Error!void {
        const body = try self.page(self.o.uscode_page, self.o.delay_ms);
        var rest = body;
        while (std.mem.indexOf(u8, rest, "href=\"")) |i| {
            rest = rest[i + 6 ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
            const href = rest[0..end];
            if (std.mem.indexOf(u8, href, "/xml_uscAll@") == null or !std.mem.endsWith(u8, href, ".zip")) continue;
            const base = self.o.uscode_page[0 .. std.mem.lastIndexOfScalar(u8, self.o.uscode_page, '/').? + 1];
            const url = if (std.mem.indexOf(u8, href, "://") != null) href else try std.fmt.allocPrint(self.arena, "{s}{s}", .{ base, std.mem.trimStart(u8, href, "/") });
            return self.add(url, try std.fmt.allocPrint(self.arena, "uscode/{s}", .{std.fs.path.basenamePosix(href)}), 0);
        }
        return error.BadListing;
    }

    /// The server's directory page: `... 630740 <A HREF="/documents/mcl/Chapter%201.xml">Chapter 1.xml</A>`.
    fn michigan(self: *Lister) Error!void {
        const body = try self.page(self.o.michigan_dir, self.o.michigan_delay_ms);
        var at: usize = 0;
        while (std.ascii.findIgnoreCasePos(body, at, "<a href=\"")) |i| {
            const start = i + 9;
            const end = std.mem.indexOfScalarPos(u8, body, start, '"') orelse break;
            at = end;
            const href = body[start..end];
            if (!std.ascii.endsWithIgnoreCase(href, ".xml")) continue;
            const name = try percentDecode(self.arena, std.fs.path.basenamePosix(href));
            var j = std.mem.trimEnd(u8, body[0..i], " ").len;
            const size_end = j;
            while (j > 0 and std.ascii.isDigit(body[j - 1])) j -= 1;
            const size = std.fmt.parseInt(u64, body[j..size_end], 10) catch 0;
            const url = try std.fmt.allocPrint(self.arena, "{s}{s}", .{ self.o.michigan_dir, std.fs.path.basenamePosix(href) });
            try self.add(url, try std.fmt.allocPrint(self.arena, "michigan/statutes/{s}", .{name}), size);
        }
        if (self.items.items.len == 0) return error.BadListing;
    }

    const Entry = struct { name: []const u8, folder: bool = false, link: []const u8 = "", size: u64 = 0 };

    /// GovInfo's JSON folders. Where a ZIP holds everything below a folder, only it is taken.
    fn govinfo(self: *Lister, url: []const u8, collection: []const u8, year: ?[]const u8, parts: []const []const u8) Error!void {
        const body = try self.page(url, self.o.delay_ms);
        const Listing = struct { files: []const Entry };
        const listing = std.json.parseFromSliceLeaky(Listing, self.arena, body, .{ .ignore_unknown_fields = true }) catch return error.BadListing;
        const yearly = std.mem.eql(u8, collection, "CFR") or std.mem.eql(u8, collection, "FR");
        const bundle: ?[]const u8 = if (yearly and (parts.len == 1 or (parts.len == 2 and std.mem.eql(u8, collection, "CFR"))))
            try std.fmt.allocPrint(self.arena, "{s}-{s}{s}{s}.zip", .{ collection, parts[0], if (parts.len == 2) "-" else "", if (parts.len == 2) parts[1] else "" })
        else if (std.mem.eql(u8, collection, "PLAW") and parts.len == 2)
            try std.fmt.allocPrint(self.arena, "PLAW-{s}-{s}.zip", .{ parts[0], parts[1] })
        else
            null;
        if (bundle) |b| for (listing.files) |f| if (!f.folder and std.mem.eql(u8, f.name, b)) return self.govinfoFile(f);
        for (listing.files) |f| {
            if (!f.folder) {
                try self.govinfoFile(f);
                continue;
            }
            if (!safeName(f.name) or std.mem.eql(u8, f.name, "resources") or parts.len >= 4) continue;
            if (yearly and parts.len == 0) if (year) |y| if (!std.mem.eql(u8, y, f.name)) continue;
            const below = try std.mem.concat(self.arena, []const u8, &.{ parts, &.{f.name} });
            const next = try std.fmt.allocPrint(self.arena, "{s}{s}/{s}", .{ self.o.govinfo_json, collection, try std.mem.join(self.arena, "/", below) });
            try self.govinfo(next, collection, year, below);
        }
    }

    fn govinfoFile(self: *Lister, f: Entry) Error!void {
        if (!std.mem.startsWith(u8, f.link, self.o.govinfo_files)) return;
        const ext = std.fs.path.extension(f.name);
        if (!std.ascii.eqlIgnoreCase(ext, ".xml") and !std.ascii.eqlIgnoreCase(ext, ".zip")) return;
        const rel = try percentDecode(self.arena, f.link[self.o.govinfo_files.len..]);
        try self.add(f.link, try std.fmt.allocPrint(self.arena, "govinfo/{s}", .{rel}), f.size);
    }

    fn cap(self: *Lister, reporter: []const u8) Error!void {
        const dir = try std.fmt.allocPrint(self.arena, "{s}{s}/", .{ self.o.cap_root, reporter });
        const body = try self.page(dir, self.o.delay_ms);
        var rest = body;
        while (std.mem.indexOf(u8, rest, "href=")) |i| {
            rest = rest[i + 5 ..];
            if (rest.len < 2 or (rest[0] != '\'' and rest[0] != '"')) continue;
            const end = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse break;
            const href = rest[1..end];
            // Only the volume ZIPs: the tar files hold page scans, and the PDFs are scans.
            if (!std.mem.startsWith(u8, href, dir) or !std.mem.endsWith(u8, href, ".zip")) continue;
            const name = href[dir.len..];
            if (std.mem.indexOfScalar(u8, name, '/') != null) continue;
            try self.add(href, try std.fmt.allocPrint(self.arena, "cap/{s}/{s}", .{ reporter, name }), 0);
        }
        if (self.items.items.len == 0) return error.BadListing;
    }

    /// The newest session's database: it holds the codes as they stand. The directory gives only rounded sizes, but
    /// the date each file was written, which is how a newer week is told from the one already here.
    fn california(self: *Lister) Error!void {
        const body = try self.page(self.o.california_dir, self.o.delay_ms);
        var best: []const u8 = "";
        var modified: i64 = 0;
        var rest = body;
        while (between(&rest, "<a href=\"", "\"")) |name| {
            if (name.len != 16 or !std.mem.startsWith(u8, name, "pubinfo_") or !std.mem.endsWith(u8, name, ".zip")) continue;
            for (name[8..12]) |c| if (!std.ascii.isDigit(c)) break else {};
            _ = std.fmt.parseInt(u16, name[8..12], 10) catch continue;
            if (!std.mem.lessThan(u8, best, name)) continue;
            best = name;
            var after = rest;
            modified = if (between(&after, "<td align=\"right\">", "</td>")) |d| listedTime(d) else 0;
        }
        if (best.len == 0) return error.BadListing;
        try self.add(try std.fmt.allocPrint(self.arena, "{s}{s}", .{ self.o.california_dir, best }), try std.fmt.allocPrint(self.arena, "california/{s}", .{best}), 0);
        if (self.items.items.len > 0) self.items.items[self.items.items.len - 1].modified = modified;
    }

    /// The list the Legislature's download page reads. It gives no sizes or dates, so the files (small) are fetched
    /// anew each time.
    fn texas(self: *Lister) Error!void {
        const body = std.mem.trimStart(u8, try self.page(self.o.texas_codes, self.o.delay_ms), "\u{feff}");
        const Code = struct { Html: []const u8 = "" };
        const list = std.json.parseFromSliceLeaky(struct { StatuteCode: []const Code }, self.arena, body, .{ .ignore_unknown_fields = true }) catch return error.BadListing;
        for (list.StatuteCode) |c| {
            if (!std.mem.startsWith(u8, c.Html, "/Zips/") or !std.mem.endsWith(u8, c.Html, ".htm.zip")) continue;
            const before = self.items.items.len;
            try self.add(try std.fmt.allocPrint(self.arena, "{s}{s}", .{ self.o.texas_files, c.Html }), try std.fmt.allocPrint(self.arena, "texas/{s}", .{c.Html["/Zips/".len..]}), 0);
            if (self.items.items.len > before) self.items.items[before].modified = always_again;
        }
        if (self.items.items.len == 0) return error.BadListing;
    }

    /// The newest dated set of the tables the reader needs, from the bucket's listing.
    fn courtlistener(self: *Lister) Error!void {
        const tables = [_][]const u8{ "courts-", "dockets-", "opinion-clusters-", "citations-", "opinions-" };
        var found: std.ArrayList(struct { name: []const u8, size: u64 }) = .empty;
        var token: []const u8 = "";
        var pages: u32 = 0;
        while (pages < 100) : (pages += 1) {
            var url: std.ArrayList(u8) = .empty;
            try url.print(self.arena, "{s}?list-type=2&prefix=bulk-data/", .{self.o.courtlistener_root});
            if (token.len > 0) {
                try url.appendSlice(self.arena, "&continuation-token=");
                for (token) |c| if (std.ascii.isAlphanumeric(c)) try url.append(self.arena, c) else try url.print(self.arena, "%{X:0>2}", .{c});
            }
            const body = try self.page(url.items, self.o.delay_ms);
            var rest = body;
            while (between(&rest, "<Contents>", "</Contents>")) |obj| {
                var inner = obj;
                const key = between(&inner, "<Key>", "</Key>") orelse continue;
                inner = obj;
                const size = std.fmt.parseInt(u64, between(&inner, "<Size>", "</Size>") orelse "", 10) catch continue;
                if (!std.mem.startsWith(u8, key, "bulk-data/") or !std.mem.endsWith(u8, key, ".csv.bz2")) continue;
                try found.append(self.arena, .{ .name = key["bulk-data/".len..], .size = size });
            }
            var again = body;
            token = between(&again, "<NextContinuationToken>", "</NextContinuationToken>") orelse break;
        }
        // The date of the newest opinions file, then that date's other tables.
        var date: []const u8 = "";
        for (found.items) |f| {
            const d = dateOf(f.name, "opinions-") orelse continue;
            if (std.mem.lessThan(u8, date, d)) date = d;
        }
        if (date.len == 0) return error.BadListing;
        for (tables) |t| {
            const want = try std.fmt.allocPrint(self.arena, "{s}{s}.csv.bz2", .{ t, date });
            for (found.items) |f| if (std.mem.eql(u8, f.name, want)) {
                try self.add(try std.fmt.allocPrint(self.arena, "{s}bulk-data/{s}", .{ self.o.courtlistener_root, f.name }), try std.fmt.allocPrint(self.arena, "courtlistener/{s}", .{f.name}), f.size);
                break;
            } else {} else return error.BadListing;
        }
    }
};

/// The text between the next `open` and `close`, moving `rest` past it.
fn between(rest: *[]const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, rest.*, open) orelse return null;
    const after = rest.*[i + open.len ..];
    const j = std.mem.indexOf(u8, after, close) orelse return null;
    rest.* = after[j + close.len ..];
    return after[0..j];
}

/// `2026-12-13 21:22` as seconds, or 0.
fn listedTime(text: []const u8) i64 {
    const s = std.mem.trim(u8, text, " ");
    if (s.len != 16) return 0;
    const day = cap.decisionTime(s[0..10]) orelse return 0;
    const hour = std.fmt.parseInt(u8, s[11..13], 10) catch return 0;
    const minute = std.fmt.parseInt(u8, s[14..16], 10) catch return 0;
    return day + @as(i64, hour) * 3600 + @as(i64, minute) * 60;
}

fn dateOf(name: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, prefix) or name.len < prefix.len + 10) return null;
    const d = name[prefix.len..][0..10];
    for (d, 0..) |c, i| if (if (i == 4 or i == 7) c != '-' else !std.ascii.isDigit(c)) return null;
    return d;
}

/// Lists what `spec` holds. Everything returned is in `arena`.
pub fn plan(gpa: Allocator, io: Io, arena: Allocator, spec: []const u8, control: *connector.Control, o: Options) Error!Plan {
    if (!have_http) return error.NotAvailable;
    if (!validSpec(spec)) return error.UnknownCollection;
    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    cabundle.load(&client.ca_bundle, gpa, io, .builtin) catch return error.Network;
    client.now = Io.Clock.real.now(io);
    var l: Lister = .{ .gpa = gpa, .arena = arena, .client = &client, .control = control, .o = o };
    var it = std.mem.splitScalar(u8, spec, ':');
    const kind = it.next().?;
    const name = it.next() orelse "";
    const year = it.next();
    if (std.mem.eql(u8, kind, "uscode")) try l.uscode() else if (std.mem.eql(u8, kind, "michigan")) try l.michigan() else if (std.mem.eql(u8, kind, "cap")) try l.cap(name) else if (std.mem.eql(u8, kind, "courtlistener")) try l.courtlistener() else if (std.mem.eql(u8, kind, "california")) try l.california() else if (std.mem.eql(u8, kind, "texas")) try l.texas() else {
        try l.govinfo(try std.fmt.allocPrint(arena, "{s}{s}", .{ o.govinfo_json, name }), name, year, &.{});
        if (l.items.items.len == 0) return error.BadListing;
    }
    var out: Plan = .{ .collection = try arena.dupe(u8, spec), .listed_at = Io.Clock.real.now(io).toSeconds(), .items = l.items.items };
    for (out.items) |i| {
        if (i.size == 0) out.unknown += 1 else out.bytes += i.size;
    }
    return out;
}

// ------------------------------------------------------------------ the saved list

fn planPath(arena: Allocator, dir: []const u8, spec: []const u8) Allocator.Error![]const u8 {
    const flat = try arena.dupe(u8, spec);
    std.mem.replaceScalar(u8, flat, ':', '-');
    return std.fmt.allocPrint(arena, "{s}/.plan-{s}.json", .{ dir, flat });
}

pub fn savePlan(io: Io, arena: Allocator, dir: []const u8, p: Plan) Error!void {
    Io.Dir.cwd().createDirPath(io, dir) catch return error.Io;
    const text = try std.json.Stringify.valueAlloc(arena, p, .{});
    Io.Dir.cwd().writeFile(io, .{ .sub_path = try planPath(arena, dir, p.collection), .data = text }) catch return error.Io;
}

/// The list saved for `spec`, or null when there is none that can be read.
pub fn loadPlan(io: Io, arena: Allocator, dir: []const u8, spec: []const u8) Allocator.Error!?Plan {
    const text = Io.Dir.cwd().readFileAlloc(io, try planPath(arena, dir, spec), arena, .limited(128 * 1024 * 1024)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return std.json.parseFromSliceLeaky(Plan, arena, text, .{ .ignore_unknown_fields = true }) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else null;
}

/// Every saved list in the folder.
pub fn savedPlans(io: Io, arena: Allocator, dir: []const u8) Allocator.Error![]const Plan {
    var out: std.ArrayList(Plan) = .empty;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, ".plan-") or !std.mem.endsWith(u8, e.name, ".json")) continue;
        const text = d.readFileAlloc(io, e.name, arena, .limited(128 * 1024 * 1024)) catch continue;
        try out.append(arena, std.json.parseFromSliceLeaky(Plan, arena, text, .{ .ignore_unknown_fields = true }) catch continue);
    }
    std.mem.sort(Plan, out.items, {}, struct {
        fn less(_: void, a: Plan, b: Plan) bool {
            return std.mem.lessThan(u8, a.collection, b.collection);
        }
    }.less);
    return out.items;
}

// ------------------------------------------------------------------ fetching

/// Whether the first bytes are what the name promises (and not an error page).
fn looksRight(path: []const u8, head: []const u8) bool {
    if (std.ascii.endsWithIgnoreCase(path, ".zip")) return std.mem.startsWith(u8, head, "PK");
    if (std.ascii.endsWithIgnoreCase(path, ".bz2")) return std.mem.startsWith(u8, head, "BZh");
    // Text, possibly UTF-16: compare the letters, skipping zero bytes and a byte-order mark.
    var plain: [64]u8 = undefined;
    var n: usize = 0;
    for (head) |c| {
        if (n == plain.len) break;
        if (c == 0 or c >= 0x80 or (n == 0 and std.ascii.isWhitespace(c))) continue;
        plain[n] = std.ascii.toLower(c);
        n += 1;
    }
    return !std.mem.startsWith(u8, plain[0..n], "<!doctype html") and !std.mem.startsWith(u8, plain[0..n], "<html");
}

const FileError = error{ Network, Cancelled, Refused, Bad, Io, OutOfMemory };

const Task = union(enum) {
    done: FileError!u64,
    watch: kiwix.Error,
};

fn watch(io: Io, control: *connector.Control, activity: *kiwix.Activity, stall_seconds: u32) kiwix.Error {
    while (true) {
        io.sleep(.fromMilliseconds(500), .awake) catch return error.Cancelled;
        if (control.isCancelled()) return error.Cancelled;
        if (kiwix.nowNs(io) - activity.last_ns.load(.monotonic) > @as(i64, stall_seconds) * std.time.ns_per_s) return error.Stalled;
    }
}

/// Fetches into `part`, continuing what is there when the publisher's copy is still the one it came from.
fn transfer(client: *http.Client, arena: Allocator, item: Item, part: []const u8, control: *connector.Control, activity: *kiwix.Activity, o: Options) FileError!u64 {
    const io = client.io;
    var file = Io.Dir.cwd().createFile(io, part, .{ .truncate = false, .read = true }) catch return error.Io;
    defer file.close(io);
    var have = file.length(io) catch return error.Io;
    const tag_path = try std.fmt.allocPrint(arena, "{s}.tag", .{part});
    const tag: ?[]const u8 = Io.Dir.cwd().readFileAlloc(io, tag_path, arena, .limited(512)) catch null;
    // Without a tag a partial file cannot be told from an older edition's.
    if (have > 0 and (tag == null or (item.size > 0 and have > item.size))) {
        file.setLength(io, 0) catch return error.Io;
        have = 0;
    }
    var current = item.url;
    var hops: u32 = 0;
    while (true) {
        if (!schemeOk(current, o)) return error.Bad;
        const uri = std.Uri.parse(current) catch return error.Bad;
        var extra: [2]http.Header = undefined;
        var n_extra: usize = 0;
        if (have > 0) {
            extra[0] = .{ .name = "range", .value = try std.fmt.allocPrint(arena, "bytes={d}-", .{have}) };
            extra[1] = .{ .name = "if-range", .value = tag.? };
            n_extra = 2;
        }
        var request = client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{ .user_agent = .{ .override = o.user_agent }, .accept_encoding = .{ .override = "identity" } },
            .extra_headers = extra[0..n_extra],
        }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Cancelled,
            else => error.Network,
        };
        defer request.deinit();
        request.sendBodiless() catch return error.Network;
        var redirect_buffer: [0]u8 = undefined;
        var response = request.receiveHead(&redirect_buffer) catch |e| return if (e == error.Canceled) error.Cancelled else error.Network;
        const status: u16 = @backingInt(response.head.status);
        if (status >= 300 and status < 400) {
            hops += 1;
            if (hops > 5) return error.Bad;
            current = kiwix.resolveLocation(arena, current, response.head.location orelse return error.Bad) catch return error.OutOfMemory;
            continue;
        }
        if (status == 416) {
            file.setLength(io, 0) catch return error.Io;
            have = 0;
            continue;
        }
        if (status != 200 and status != 206) return if (status == 429 or status >= 500) error.Network else error.Refused;
        if (status == 200 and have > 0) {
            file.setLength(io, 0) catch return error.Io;
            have = 0;
        }
        var hit = response.head.iterateHeaders();
        var new_tag: ?[]const u8 = null;
        while (hit.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "etag") and !std.mem.startsWith(u8, h.value, "W/")) new_tag = try arena.dupe(u8, h.value);
            if (new_tag == null and std.ascii.eqlIgnoreCase(h.name, "last-modified")) new_tag = try arena.dupe(u8, h.value);
        }
        if (new_tag) |t| Io.Dir.cwd().writeFile(io, .{ .sub_path = tag_path, .data = t }) catch return error.Io;
        const length = response.head.content_length;
        const total: u64 = if (item.size > 0) item.size else if (length) |n| have + n else 0;

        var tbuf: [64]u8 = undefined;
        const body = response.reader(&tbuf);
        var chunk: [64 * 1024]u8 = undefined;
        var done = have;
        while (true) {
            const n = body.readSliceShort(&chunk) catch return error.Network;
            if (n == 0) break;
            if (total > 0 and done + n > total) return error.Bad;
            file.writePositionalAll(io, chunk[0..n], done) catch return error.Io;
            done += n;
            control.setProgress(done, total);
            activity.last_ns.store(kiwix.nowNs(io), .monotonic);
        }
        if (total > 0 and done != total) return error.Network; // cut short: kept for another try
        var head: [512]u8 = undefined;
        var bufs = [_][]u8{&head};
        const n_head = file.readPositional(io, &bufs, 0) catch return error.Io;
        if (done == 0 or !looksRight(item.path, head[0..n_head])) return error.Bad;
        activity.last_ns.store(kiwix.nowNs(io) + 30 * 60 * std.time.ns_per_s, .monotonic);
        file.sync(io) catch return error.Io;
        return done;
    }
}

fn record(io: Io, arena: Allocator, dir: []const u8, item: Item, size: u64) Error!void {
    const line = try std.json.Stringify.valueAlloc(arena, .{
        .url = item.url,
        .path = item.path,
        .size = size,
        .fetched_at = Io.Clock.real.now(io).toSeconds(),
        .checked = if (item.size > 0) "size as listed, first bytes" else "first bytes",
        .checksum = @as(?[]const u8, null),
    }, .{});
    const path = try std.fmt.allocPrint(arena, "{s}/downloads.jsonl", .{dir});
    var f = Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true }) catch return error.Io;
    defer f.close(io);
    const at = f.length(io) catch return error.Io;
    f.writePositionalAll(io, line, at) catch return error.Io;
    f.writePositionalAll(io, "\n", at + line.len) catch return error.Io;
}

/// Fetches the files of `p` into `dir`. A file already there with the listed size is left alone. Progress is in files.
pub fn download(gpa: Allocator, io: Io, p: Plan, dir: []const u8, control: *connector.Control, o: Options) Error!Report {
    if (!have_http) return error.NotAvailable;
    Io.Dir.cwd().createDirPath(io, dir) catch return error.Io;
    var sizes: std.heap.ArenaAllocator = .init(gpa);
    defer sizes.deinit();
    var needed: u64 = 0;
    for (p.items) |item| {
        if (!safePath(item.path)) return error.BadListing;
        const full = try std.fmt.allocPrint(sizes.allocator(), "{s}/{s}", .{ dir, item.path });
        const have: ?u64 = if (Io.Dir.cwd().statFile(io, full, .{})) |s| s.size else |_| null;
        if (have == null) needed += item.size;
    }
    if (kiwix.freeBytes(dir)) |free| if (free < needed +| o.reserve_bytes) return error.NoSpace;

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    cabundle.load(&client.ca_bundle, gpa, io, .builtin) catch return error.Network;
    client.now = Io.Clock.real.now(io);

    var report: Report = .{};
    var failures_in_a_row: u32 = 0;
    for (p.items) |item| {
        if (control.isCancelled()) return error.Cancelled;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, item.path });
        if (Io.Dir.cwd().statFile(io, full, .{})) |s| {
            // With no listed size, a finished file is taken as it is.
            // A file written since the publisher's last change (half a day's margin for its time zone) is current.
            const stale = item.modified != 0 and s.mtime.toSeconds() < item.modified + 12 * 3600;
            if (!stale and (item.size == 0 or s.size == item.size)) {
                report.skipped += 1;
                continue;
            }
        } else |_| {}
        if (kiwix.freeBytes(dir)) |free| if (free < item.size +| o.reserve_bytes) return error.NoSpace;
        Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?) catch return error.Io;
        const part = try std.fmt.allocPrint(arena, "{s}.part", .{full});
        const delay = if (std.mem.startsWith(u8, item.url, o.michigan_dir)) o.michigan_delay_ms else o.delay_ms;
        var tries: u32 = 0;
        const got: ?u64 = while (tries < 4) : (tries += 1) {
            io.sleep(.fromMilliseconds(delay + 2000 * tries), .awake) catch return error.Cancelled;
            var activity: kiwix.Activity = .{};
            activity.last_ns.store(kiwix.nowNs(io), .monotonic);
            var buffer: [2]Task = undefined;
            var select: Io.Select(Task) = .init(io, &buffer);
            select.concurrent(.done, transfer, .{ &client, arena, item, part, control, &activity, o }) catch return error.Network;
            select.concurrent(.watch, watch, .{ io, control, &activity, o.stall_seconds }) catch {
                select.cancelDiscard();
                return error.Network;
            };
            const first = select.await() catch {
                select.cancelDiscard();
                return error.Cancelled;
            };
            select.cancelDiscard();
            switch (first) {
                .watch => |e| if (e == error.Cancelled) return error.Cancelled,
                .done => |r| if (r) |n| break n else |e| switch (e) {
                    error.Cancelled => return error.Cancelled,
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Io => return error.Io,
                    error.Bad => {
                        Io.Dir.cwd().deleteFile(io, part) catch {};
                        break null;
                    },
                    error.Refused => break null,
                    error.Network => {},
                },
            }
        } else null;
        if (got) |n| {
            Io.Dir.cwd().rename(part, Io.Dir.cwd(), full, io) catch return error.Io;
            Io.Dir.cwd().deleteFile(io, try std.fmt.allocPrint(arena, "{s}.tag", .{part})) catch {};
            try record(io, arena, dir, item, n);
            report.fetched += 1;
            report.bytes += n;
            failures_in_a_row = 0;
        } else {
            report.failed += 1;
            control.rejectAt(.network, item.url);
            failures_in_a_row += 1;
            if (failures_in_a_row >= 10) return error.Network;
        }
    }
    return report;
}

const testing = std.testing;
const nettest = @import("connectors/nettest.zig");

test "collection names, safe paths and first bytes" {
    for ([_][]const u8{ "uscode", "michigan", "courtlistener", "california", "texas", "govinfo:CFR:2025", "govinfo:ECFR", "cap:mich-app" }) |s| try testing.expect(validSpec(s));
    for ([_][]const u8{ "", "govinfo:XYZ", "cap:../x", "cap", "govinfo:CFR:../", "other" }) |s| try testing.expect(!validSpec(s));
    try testing.expect(safePath("michigan/statutes/Chapter 1.xml"));
    try testing.expect(!safePath("a/../b"));
    try testing.expect(!safePath("/etc/x"));
    try testing.expect(looksRight("x.xml", "\xff\xfe<\x00M\x00"));
    try testing.expect(!looksRight("x.xml", "  <!DOCTYPE html>"));
    try testing.expect(!looksRight("x.zip", "<html>"));
}

test "a directory is listed with its sizes, then fetched once, with a record" {
    if (!have_http) return;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const xml = "<MCLChapterInfo></MCLChapterInfo>";
    const index = "<pre> 8/22/2025  5:40 PM      " ++ std.fmt.comptimePrint("{d}", .{xml.len}) ++ " <A HREF=\"/documents/mcl/Chapter%201.xml\">Chapter 1.xml</A><br> 1/1/2026 9:00 AM 10 <A HREF=\"/documents/mcl/bad.xml\">bad.xml</A><br></pre>";
    var srv: nettest.TestServer = undefined;
    try srv.open();
    try srv.serve(&.{
        .{ .path = "/mcl/", .body = index },
        .{ .path = "/mcl/Chapter%201.xml", .content_type = "text/xml", .body = xml },
        .{ .path = "/mcl/bad.xml", .body = "<html>gone</html>" },
    });
    defer srv.stop();
    const o: Options = .{ .michigan_dir = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcl/", .{srv.port}), .allow_http = true, .delay_ms = 0, .michigan_delay_ms = 0, .reserve_bytes = 0 };
    var ctl: connector.Control = .{};
    const p = try plan(testing.allocator, testing.io, a, "michigan", &ctl, o);
    try testing.expectEqual(@as(usize, 2), p.items.len);
    try testing.expectEqual(@as(u64, xml.len + 10), p.bytes);

    var db: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try savePlan(testing.io, a, dir, p);
    const saved = (try loadPlan(testing.io, a, dir, "michigan")).?;
    try testing.expectEqualStrings("michigan/statutes/Chapter 1.xml", saved.items[0].path);
    try testing.expectEqual(@as(usize, 1), (try savedPlans(testing.io, a, dir)).len);

    const first = try download(testing.allocator, testing.io, saved, dir, &ctl, o);
    try testing.expectEqual(@as(u64, 1), first.fetched);
    try testing.expectEqual(@as(u64, 1), first.failed); // an error page, not the file
    try testing.expectEqualStrings(xml, try tmp.dir.readFileAlloc(testing.io, "michigan/statutes/Chapter 1.xml", a, .limited(100)));
    const log = try tmp.dir.readFileAlloc(testing.io, "downloads.jsonl", a, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, log, "\"checksum\":null") != null);
    const again = try download(testing.allocator, testing.io, saved, dir, &ctl, o);
    try testing.expectEqual(@as(u64, 1), again.skipped);
    try testing.expectError(error.NoSpace, download(testing.allocator, testing.io, .{ .collection = "michigan", .items = &.{.{ .url = "http://127.0.0.1:1/x", .path = "x.xml", .size = 1 << 60 }} }, dir, &ctl, o));
}

test "the time a directory listing gives a file" {
    try testing.expectEqual(@as(i64, 1797196920), listedTime("2026-12-13 21:22  "));
    try testing.expectEqual(@as(i64, 0), listedTime("-"));
}
