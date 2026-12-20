//! The `commoncrawl` connector: indexes the pages of chosen sites as Common Crawl archived them
//! (docs/decisions/0091). It asks Common Crawl's URL index which records hold those sites and fetches only those,
//! by byte range; the sites themselves are never contacted. It uses the network, so like the crawler it is opt-in,
//! needs a configured user agent and waits `delay_ms` between requests.
//!
//! A record is one gzip member holding a WARC response, read by the `dump` connector's WARC reader.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;
const config = @import("../config.zig");
const api = @import("../connector.zig");
const files = @import("files.zig");
const crawl = @import("crawl.zig");
const dump = @import("dump.zig");
const fetch = @import("crawl/fetch.zig");
const cabundle = @import("crawl/cabundle.zig");
const domainlist = @import("../domainlist.zig");

pub const kind = "commoncrawl";
pub const default_index_url = "https://index.commoncrawl.org";
pub const default_data_url = "https://data.commoncrawl.org";
pub const default_max_records: u32 = 1000;
pub const hard_max_records: u32 = 1_000_000;
pub const max_sites = 100;
/// The largest compressed record fetched; pages above it are skipped.
const max_record_bytes = 4 * 1024 * 1024;
const max_index_bytes = 32 * 1024 * 1024;
/// This many records in a row that cannot be fetched end the run.
const max_failures_in_a_row = 10;
const attempts = 4;

const allowed_options = [_][]const u8{ "sites", "collection", "user_agent", "max_records", "delay_ms", "timeout_seconds", "ca_bundle", "language", "index_url", "data_url" };

/// A site as the URL index takes it: `example.org`, `example.org/docs/*` or `*.example.org`.
fn validSite(s: []const u8) bool {
    if (s.len == 0 or s.len > 500) return false;
    for (s) |c| if (c <= ' ' or c >= 0x7f or c == '"' or c == '&' or c == '#' or c == '?') return false;
    if (std.mem.indexOf(u8, s, "://") != null) return false;
    const host_end = std.mem.indexOfScalar(u8, s, '/') orelse s.len;
    var host = s[0..host_end];
    if (std.mem.startsWith(u8, host, "*.")) host = host[2..];
    // A whole top-level domain would be billions of records.
    return std.mem.indexOfScalar(u8, host, '.') != null and std.mem.indexOfScalar(u8, host, '*') == null;
}

fn validCollection(s: []const u8) bool {
    if (std.mem.eql(u8, s, "latest")) return true;
    if (s.len > 40 or !std.mem.startsWith(u8, s, "CC-MAIN-")) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

pub fn validate(source: config.Source, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    for (source.options) |o| {
        var known = false;
        for (allowed_options) |k| {
            if (std.mem.eql(u8, k, o.key)) known = true;
        }
        if (!known) {
            diag.set("", crawl.key(&kbuf, source, o.key), "unknown option for kind \"commoncrawl\"", .{});
            return error.UnknownKey;
        }
    }
    const sites = (try crawl.needString(source, "sites", true, diag)).?;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, sites, ", \t\r\n");
    while (it.next()) |s| : (n += 1) if (!validSite(s)) {
        diag.set("", crawl.key(&kbuf, source, "sites"), "\"{s}\" is not a site: write example.org, example.org/docs/* or *.example.org, without http://", .{s});
        return error.InvalidValue;
    };
    if (n == 0 or n > max_sites) {
        diag.set("", crawl.key(&kbuf, source, "sites"), "name 1 to {d} sites", .{max_sites});
        return error.InvalidValue;
    }
    if (try crawl.needString(source, "collection", false, diag)) |c| if (!validCollection(c)) {
        diag.set("", crawl.key(&kbuf, source, "collection"), "must be \"latest\" or a crawl's id such as \"CC-MAIN-2026-47\"", .{});
        return error.InvalidValue;
    };
    const ua = (try crawl.needString(source, "user_agent", true, diag)).?;
    if (!crawl.validUserAgent(ua)) {
        diag.set("", crawl.key(&kbuf, source, "user_agent"), "must be 1-200 printable ASCII characters starting with a product name, e.g. \"mysearch/1.0 (+https://example.org/about)\"", .{});
        return error.InvalidValue;
    }
    for ([_][]const u8{ "index_url", "data_url" }) |name| {
        if (try crawl.needString(source, name, false, diag)) |u| {
            const ok = (std.mem.startsWith(u8, u, "https://") or std.mem.startsWith(u8, u, "http://")) and !std.mem.endsWith(u8, u, "/") and std.mem.indexOfAny(u8, u, " \t\r\n?#") == null;
            if (!ok) {
                diag.set("", crawl.key(&kbuf, source, name), "must start with http:// or https://, have no trailing slash, query or fragment", .{});
                return error.InvalidValue;
            }
        }
    }
    try crawl.intOption(source, "max_records", 1, hard_max_records, diag);
    try crawl.intOption(source, "delay_ms", crawl.min_delay_ms, crawl.max_delay_ms, diag);
    try crawl.intOption(source, "timeout_seconds", 1, crawl.max_timeout_s, diag);
    _ = try crawl.needString(source, "ca_bundle", false, diag);
    if (try crawl.needString(source, "language", false, diag)) |l| if (!files.validLanguageTag(l)) {
        diag.set("", crawl.key(&kbuf, source, "language"), "must be a language tag such as \"en\"", .{});
        return error.InvalidValue;
    };
}

/// Where a record is, from one line of the index.
const Record = struct { url: []const u8, filename: []const u8, offset: u64, length: u64 };

fn parseRecord(a: Allocator, line: []const u8) ?Record {
    const Json = struct { url: []const u8, filename: []const u8, offset: []const u8, length: []const u8 };
    const j = std.json.parseFromSliceLeaky(Json, a, line, .{ .ignore_unknown_fields = true }) catch return null;
    // The file name becomes part of a request: only the crawl's own files.
    if (!std.mem.startsWith(u8, j.filename, "crawl-data/") or std.mem.indexOf(u8, j.filename, "..") != null or j.filename.len > 300) return null;
    for (j.filename) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_./", c) == null) return null;
    const offset = std.fmt.parseInt(u64, j.offset, 10) catch return null;
    const length = std.fmt.parseInt(u64, j.length, 10) catch return null;
    if (length == 0 or offset > std.math.maxInt(u64) - length) return null;
    return .{ .url = j.url, .filename = j.filename, .offset = offset, .length = length };
}

fn hostOfUrl(url: []const u8) []const u8 {
    const start = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const end = std.mem.indexOfAnyPos(u8, url, start, "/?#:") orelse url.len;
    return url[start..end];
}

pub const CommonCrawlConnector = struct {
    gpa: Allocator,
    io: Io,
    /// Reads the WARC records and submits the documents.
    reader: dump.DumpConnector,
    sites: []const u8,
    collection: []const u8,
    user_agent: []const u8,
    index_url: []const u8,
    data_url: []const u8,
    max_records: u32,
    delay_ms: u32,
    timeout_s: u32,
    ca: cabundle.Choice,
    checkpoint_buf: std.ArrayList(u8) = .empty,
    /// Owns the strings above.
    strings: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, io: Io, source: config.Source) Allocator.Error!CommonCrawlConnector {
        var strings = std.heap.ArenaAllocator.init(gpa);
        errdefer strings.deinit();
        const a = strings.allocator();
        var ca: cabundle.Choice = .builtin;
        if (source.optionString("ca_bundle")) |c| {
            if (std.mem.eql(u8, c, "system")) {
                ca = .system;
            } else if (!std.mem.eql(u8, c, "builtin")) {
                ca = .{ .file = try a.dupe(u8, c) };
            }
        }
        var opts = [_]config.Option{
            .{ .key = "path", .value = .{ .string = "." } },
            .{ .key = "format", .value = .{ .string = "warc" } },
            .{ .key = "language", .value = .{ .string = source.optionString("language") orelse "" } },
        };
        const reader = try dump.DumpConnector.init(gpa, io, .{ .name = source.name, .kind = dump.kind, .options = opts[0..if (source.optionString("language") != null) 3 else 2] });
        return .{
            .gpa = gpa,
            .io = io,
            .reader = reader,
            .sites = try a.dupe(u8, source.optionString("sites").?),
            .collection = try a.dupe(u8, source.optionString("collection") orelse "latest"),
            .user_agent = try a.dupe(u8, source.optionString("user_agent").?),
            .index_url = try a.dupe(u8, source.optionString("index_url") orelse default_index_url),
            .data_url = try a.dupe(u8, source.optionString("data_url") orelse default_data_url),
            .max_records = @intCast(source.optionInt("max_records") orelse default_max_records),
            .delay_ms = @intCast(source.optionInt("delay_ms") orelse crawl.default_delay_ms),
            .timeout_s = @intCast(source.optionInt("timeout_seconds") orelse crawl.default_timeout_s),
            .ca = ca,
            .strings = strings,
        };
    }

    pub fn deinit(self: *CommonCrawlConnector) void {
        self.reader.deinit();
        self.checkpoint_buf.deinit(self.gpa);
        self.strings.deinit();
        self.* = undefined;
    }

    pub fn connector(self: *CommonCrawlConnector) api.Connector {
        return .{ .ptr = self, .vtable = &.{ .info = info, .run = run } };
    }

    fn info(_: *anyopaque) api.Info {
        return .{ .kind = kind, .requires_network = true, .resumable = true };
    }

    /// Waits, in short steps so cancellation is noticed. False when cancelled.
    fn pause(self: *CommonCrawlConnector, control: *api.Control, ms: u64) bool {
        var left = ms;
        while (left > 0) {
            if (control.isCancelled()) return false;
            const step = @min(left, 200);
            self.io.sleep(.fromMilliseconds(@intCast(step)), .awake) catch return false;
            left -= step;
        }
        return !control.isCancelled();
    }

    const GetError = error{ Offline, SourceFailed, Stopped, OutOfMemory };

    /// One polite request. A service asking for patience (429, 503) or failing at its gateway (500, 502, 504: the index
    /// does both when busy) is given it, a few times with longer waits.
    fn get(self: *CommonCrawlConnector, client: *http.Client, a: Allocator, control: *api.Control, url: []const u8, limit: usize, range: ?[]const u8) GetError!fetch.Response {
        const headers: []const http.Header = if (range) |r| &.{.{ .name = "range", .value = r }} else &.{};
        var wait: u64 = self.delay_ms;
        for (0..attempts) |_| {
            if (!self.pause(control, wait)) return error.Stopped;
            const got = fetch.get(client, a, .{ .url = url, .user_agent = self.user_agent, .accept = "*/*", .max_body_bytes = limit, .extra_headers = headers }, .fromSeconds(self.timeout_s)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Stopped,
                error.Network, error.Timeout => return error.Offline,
                else => return error.SourceFailed,
            };
            switch (got.status) {
                429, 500, 502, 503, 504 => wait = @max(wait, 500) * 4,
                else => return got,
            }
        }
        return error.SourceFailed;
    }

    fn latestCollection(self: *CommonCrawlConnector, client: *http.Client, a: Allocator, control: *api.Control) GetError![]const u8 {
        const got = try self.get(client, a, control, try std.fmt.allocPrint(a, "{s}/collinfo.json", .{self.index_url}), 4 * 1024 * 1024, null);
        if (got.status != 200) return error.SourceFailed;
        const Entry = struct { id: []const u8 };
        const list = std.json.parseFromSliceLeaky([]const Entry, a, got.body, .{ .ignore_unknown_fields = true }) catch return error.SourceFailed;
        if (list.len == 0 or !validCollection(list[0].id)) return error.SourceFailed;
        return list[0].id; // the newest is listed first
    }

    fn query(self: *CommonCrawlConnector, a: Allocator, collection: []const u8, site: []const u8, tail: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{s}/{s}-index?url=", .{ self.index_url, collection });
        for (site) |c| {
            if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
        }
        try out.print(a, "&output=json&filter=status:200&filter=mime-detected:text/html&{s}", .{tail});
        return out.items;
    }

    fn run(ptr: *anyopaque, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8) api.RunError!api.Outcome {
        const self: *CommonCrawlConnector = @ptrCast(@alignCast(ptr));
        var client: http.Client = .{ .allocator = self.gpa, .io = self.io };
        defer client.deinit();
        cabundle.load(&client.ca_bundle, self.gpa, self.io, self.ca) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSource,
        };
        client.now = Io.Clock.real.now(self.io);
        self.walk(&client, sink, control, resume_from) catch |e| switch (e) {
            error.Stopped => return .{ .interrupted = true, .checkpoint = if (self.checkpoint_buf.items.len > 0) self.checkpoint_buf.items else null },
            error.OutOfMemory => return error.OutOfMemory,
            error.Offline => return error.Offline,
            error.SourceFailed => return error.SourceFailed,
        };
        return .{};
    }

    /// Every site, a page of the index at a time. The position is `collection|site|page`, so a later run goes on in
    /// the same crawl even when a newer one has appeared.
    fn walk(self: *CommonCrawlConnector, client: *http.Client, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8) GetError!void {
        var run_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer run_arena.deinit();
        const keep = run_arena.allocator();

        var collection: []const u8 = self.collection;
        var first_site: usize = 0;
        var first_page: u64 = 0;
        self.checkpoint_buf.clearRetainingCapacity();
        if (resume_from) |r| {
            var parts = std.mem.splitScalar(u8, r, '|');
            const c = parts.next() orelse "";
            const s = std.fmt.parseInt(usize, parts.next() orelse "", 10) catch 0;
            const p = std.fmt.parseInt(u64, parts.next() orelse "", 10) catch 0;
            if (validCollection(c) and !std.mem.eql(u8, c, "latest")) {
                collection = c;
                first_site = s;
                first_page = p;
                try self.checkpoint_buf.appendSlice(self.gpa, r);
            }
        }
        if (std.mem.eql(u8, collection, "latest")) collection = try self.latestCollection(client, keep, control);

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var fetched: u32 = 0;
        var failures: u32 = 0;
        var sites = std.mem.tokenizeAny(u8, self.sites, ", \t\r\n");
        var site_index: usize = 0;
        while (sites.next()) |site| : (site_index += 1) {
            if (site_index < first_site) continue;
            var list_arena = std.heap.ArenaAllocator.init(self.gpa);
            defer list_arena.deinit();
            const count = try self.get(client, list_arena.allocator(), control, try self.query(list_arena.allocator(), collection, site, "showNumPages=true"), 64 * 1024, null);
            if (count.status == 404) continue; // nothing captured
            if (count.status != 200) return error.SourceFailed;
            const Pages = struct { pages: u64 };
            const pages = std.json.parseFromSliceLeaky(Pages, list_arena.allocator(), count.body, .{ .ignore_unknown_fields = true }) catch return error.SourceFailed;

            var page: u64 = if (site_index == first_site) first_page else 0;
            while (page < pages.pages) : (page += 1) {
                var page_arena = std.heap.ArenaAllocator.init(self.gpa);
                defer page_arena.deinit();
                const a = page_arena.allocator();
                var tail: [32]u8 = undefined;
                const got = try self.get(client, a, control, try self.query(a, collection, site, std.fmt.bufPrint(&tail, "page={d}", .{page}) catch unreachable), max_index_bytes, null);
                if (got.status == 404) break;
                if (got.status != 200) return error.SourceFailed;

                var lines = std.mem.splitScalar(u8, got.body, '\n');
                while (lines.next()) |line| {
                    if (line.len == 0) continue;
                    if (fetched >= self.max_records) return;
                    var one = std.heap.ArenaAllocator.init(self.gpa);
                    defer one.deinit();
                    const b = one.allocator();
                    const rec = parseRecord(b, line) orelse {
                        control.reject(.limit);
                        continue;
                    };
                    if (seen.contains(rec.url)) continue; // captured more than once
                    try seen.put(keep, try keep.dupe(u8, rec.url), {});
                    if (domainlist.global) |l| if (l.blocked.matches(hostOfUrl(rec.url))) {
                        control.rejectAt(.banned, rec.url);
                        continue;
                    };
                    if (rec.length > max_record_bytes) {
                        control.rejectAt(.too_large, rec.url);
                        continue;
                    }
                    var range: [64]u8 = undefined;
                    const bytes = std.fmt.bufPrint(&range, "bytes={d}-{d}", .{ rec.offset, rec.offset + rec.length - 1 }) catch unreachable;
                    const url = try std.fmt.allocPrint(b, "{s}/{s}", .{ self.data_url, rec.filename });
                    fetched += 1;
                    control.setProgress(fetched, self.max_records);
                    const data: ?fetch.Response = self.get(client, b, control, url, max_record_bytes, bytes) catch |e| switch (e) {
                        error.Offline, error.SourceFailed => null,
                        else => return e,
                    };
                    if (data == null or (data.?.status != 206 and data.?.status != 200)) {
                        control.rejectAt(.network, rec.url);
                        failures += 1;
                        if (failures >= max_failures_in_a_row) return error.SourceFailed;
                        continue;
                    }
                    failures = 0;
                    switch (self.reader.readMember(sink, control, data.?.body)) {
                        .ok => {},
                        .stopped => return error.Stopped,
                        .out_of_memory => return error.OutOfMemory,
                        .bad_file => control.rejectAt(.encoding, rec.url),
                    }
                }
                // This page of the index is done.
                self.checkpoint_buf.clearRetainingCapacity();
                try self.checkpoint_buf.print(self.gpa, "{s}|{d}|{d}", .{ collection, site_index, page + 1 });
                sink.checkpoint(self.checkpoint_buf.items) catch |e| switch (e) {
                    error.Stopped => return error.Stopped,
                    else => return error.SourceFailed,
                };
            }
        }
    }
};

const testing = std.testing;
const nettest = @import("nettest.zig");

test "sites and collections that are taken" {
    for ([_][]const u8{ "example.org", "example.org/docs/*", "*.example.org" }) |s| try testing.expect(validSite(s));
    for ([_][]const u8{ "org", "*.org", "http://example.org", "a.org?x", "exa*.org", "" }) |s| try testing.expect(!validSite(s));
    try testing.expect(validCollection("CC-MAIN-2026-47"));
    try testing.expect(validCollection("latest"));
    try testing.expect(!validCollection("CC-MAIN-../x"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect(parseRecord(arena.allocator(), "{\"url\":\"u\",\"filename\":\"../etc\",\"offset\":\"1\",\"length\":\"2\"}") == null);
}

fn storedGzip(a: Allocator, data: []const u8) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll(&.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3, 1 });
    try w.writeInt(u16, @intCast(data.len), .little);
    try w.writeInt(u16, ~@as(u16, @intCast(data.len)), .little);
    try w.writeAll(data);
    try w.writeInt(u32, std.hash.Crc32.hash(data), .little);
    try w.writeInt(u32, @intCast(data.len), .little);
    return out.written();
}

test "only the records the index names are fetched, and their pages indexed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const http_answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<html><title>Lamps</title><body><p>The keeper trims the lamp.</p></body></html>";
    const record = try std.fmt.allocPrint(a, "WARC/1.0\r\nWARC-Type: response\r\nWARC-Target-URI: https://example.org/lamps\r\nWARC-Date: 2026-11-13T10:00:00Z\r\nContent-Type: application/http; msgtype=response\r\nContent-Length: {d}\r\n\r\n{s}\r\n\r\n", .{ http_answer.len, http_answer });
    const line = "{\"url\": \"https://example.org/lamps\", \"filename\": \"crawl-data/x/one.warc.gz\", \"offset\": \"10\", \"length\": \"500\", \"status\": \"200\"}\n";
    const base = "/CC-MAIN-2026-47-index?url=example.org%2F%2A&output=json&filter=status:200&filter=mime-detected:text/html&";

    var srv: nettest.TestServer = undefined;
    try srv.open();
    try srv.serve(&.{
        .{ .path = "/collinfo.json", .content_type = "application/json", .body = "[{\"id\":\"CC-MAIN-2026-47\"}]" },
        .{ .path = base ++ "showNumPages=true", .content_type = "application/json", .body = "{\"pages\": 1}" },
        .{ .path = base ++ "page=0", .content_type = "text/plain", .body = line ++ line },
        .{ .path = "/crawl-data/x/one.warc.gz", .content_type = "application/octet-stream", .body = try storedGzip(a, record) },
    });
    defer srv.stop();
    const at = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{srv.port});
    const opts = [_]config.Option{
        .{ .key = "sites", .value = .{ .string = "example.org/*" } },
        .{ .key = "user_agent", .value = .{ .string = "t/1" } },
        .{ .key = "index_url", .value = .{ .string = at } },
        .{ .key = "data_url", .value = .{ .string = at } },
    };
    var d: config.Diagnostic = .{};
    const source: config.Source = .{ .name = "cc", .kind = kind, .options = &opts };
    try validate(source, &d);
    var conn = try CommonCrawlConnector.init(testing.allocator, testing.io, source);
    defer conn.deinit();
    conn.delay_ms = 0; // validation forbids this; tests only
    conn.timeout_s = 5;

    var got: nettest.Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const out = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expect(!out.interrupted);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);
    try testing.expectEqualStrings("https://example.org/lamps", got.ids.items[0]);
    try testing.expectEqualStrings("Lamps", got.titles.items[0]);
    try testing.expectEqual(@as(usize, 1), srv.count("/crawl-data/x/one.warc.gz"));
}
